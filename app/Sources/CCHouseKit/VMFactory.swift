import CCHCore
import Foundation
import Virtualization

/// Builds the per-account VZ configuration (m1-plan.md §3, gateway-ffi.md §1).
enum VMFactory {
    static let shareTag = "cchshare"
    static let claudeCacheTag = "cchclaude"
    static let pluginTag = "cchplugins"
    static let desktopTag = "cchapps"
    static let desktopMetadataTag = "cchappmeta"
    /// Read-only, empty virtiofs share present *only* in `host_direct`: the guest image's
    /// `cch-netmode` unit sees this tag and switches the NIC from the static gateway address to DHCP.
    static let natMarkerTag = "cchnat"
    static let natMarkerDirectoryName = "nat-marker"
    /// Present only when the App is dark at boot (#288): guestd sees the tag and writes GTK's
    /// settings.ini before the desktop session starts Chromium. It shares the read-only guest-bin
    /// directory again, so no marker directory is kept on disk.
    static let darkMarkerTag = "cchdark"

    struct Inputs {
        var config: AccountConfig
        var paths: CCHPaths
        /// The mode to boot with (normally `config.network`).
        var network: NetworkMode
        /// `out[1]` of `cch_gateway_socketpair`: the guest's ONLY network device in `fixed_node` /
        /// `offline`. Must be nil in `host_direct`.
        var gatewayFD: Int32?
        var displayPixels: CGSize
        var consoleLog: URL
        var guestBinDir: URL? = nil
        var authorizedDesktopDisk: DesktopDiskIdentity? = nil
        var desktopMaintenance = false
        var upgrade: AccountUpgrade.Boot? = nil
        var colorScheme = GuestColorScheme.light
        var resourcePlan: VMResourcePlan? = nil
    }

    struct IsolationError: Error, CustomStringConvertible {
        var description: String
    }

    /// Folders refused at build time (changed identity / needs re-authorization), with the reason.
    typealias Rejected = [(folder: AccountConfig.SharedFolder, reason: String)]

    enum PluginDeviceUnavailableReason: String {
        case storeUnavailable = "store_unavailable"
    }

    /// A built configuration plus the folder fds that must stay open while the VM may use them.
    struct Built {
        var config: VZVirtualMachineConfiguration
        var rejected: Rejected
        var namedPins: [String: PinnedFolder]
        var pluginShareRoot: PluginArtifactStore.ShareRoot?
        var pluginDeviceUnavailableReason: PluginDeviceUnavailableReason?
        var desktopShareRoot: DesktopArtifactStore.ShareRoot?
        var desktopMetadata: DesktopAppMetadataShare?
        var desktopDisk: DesktopDiskIdentity?
        var desktopCPUCount: Int { config.cpuCount }
        var desktopMemoryMiB: UInt64 { config.memorySize / (1024 * 1024) }
        var pluginDeviceAttached: Bool { pluginShareRoot != nil }

        @discardableResult
        mutating func dropPluginShareIfMoved(in paths: CCHPaths) -> Bool {
            guard let root = pluginShareRoot, !root.isStillInPlace(in: paths) else { return false }
            config.directorySharingDevices.removeAll {
                ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag == VMFactory.pluginTag
            }
            pluginShareRoot = nil
            pluginDeviceUnavailableReason = .storeUnavailable
            VMFactory.logPluginStoreUnavailable()
            return true
        }

        @discardableResult
        mutating func dropDesktopShareIfMoved(in paths: CCHPaths, disk: URL) -> Bool {
            guard let root = desktopShareRoot,
                  !root.isStillInPlace(in: paths) || desktopMetadata?.isStillInPlace() != true ||
                    (try? DesktopDiskIdentity(disk: disk)) != desktopDisk else { return false }
            config.directorySharingDevices.removeAll {
                guard let tag = ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag else { return false }
                return tag == VMFactory.desktopTag || tag == VMFactory.desktopMetadataTag
            }
            desktopShareRoot = nil
            desktopMetadata = nil
            return true
        }
    }

    private static func logPluginStoreUnavailable() {
        NSLog("cchouse: cchplugins unavailable (store_unavailable)")
    }

    /// One share for VZ plus its pins (see `share(for:dataRoot:)`).
    struct Share {
        var share: VZMultipleDirectoryShare
        var rejected: Rejected
        var namedPins: [String: PinnedFolder]
        var pins: [PinnedFolder] { Array(namedPins.values) }
    }

    static func make(_ i: Inputs) throws -> Built {
        var built = try buildConfiguration(i)
        let disk = i.paths.disk(i.config.id)
        built.dropPluginShareIfMoved(in: i.paths)
        built.dropDesktopShareIfMoved(in: i.paths, disk: disk)
        do {
            try built.config.validate()
        } catch {
            let pluginMoved = built.dropPluginShareIfMoved(in: i.paths)
            let desktopMoved = built.dropDesktopShareIfMoved(in: i.paths, disk: disk)
            guard pluginMoved || desktopMoved else { throw error }
            try built.config.validate()
        }
        built.dropPluginShareIfMoved(in: i.paths)
        built.dropDesktopShareIfMoved(in: i.paths, disk: disk)
        try assertIsolation(built.config, mode: i.network, desktopMaintenance: i.desktopMaintenance)
        return built
    }

    // Constructing and inspecting a configuration does not require the virtualization entitlement.
    static func buildConfiguration(_ i: Inputs) throws -> Built {
        let id = i.config.id
        let diskURL = i.paths.disk(id)
        let efiURL = i.paths.efi(id)
        func requireRegularFile(_ url: URL, label: String) throws {
            var metadata = stat()
            guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
                throw RuntimeError("环境 \(id.rawValue) \(label) \(url.lastPathComponent) 缺失或不是普通文件，请恢复该文件或删除环境")
            }
        }
        try requireRegularFile(diskURL, label: "的系统盘")
        try requireRegularFile(efiURL, label: "的 EFI 文件")
        let desktopDisk = try? DesktopDiskIdentity(disk: diskURL)

        let plan = try i.resourcePlan ?? VMResourcePlan.resolve(config: i.config, purpose: .standard)
        let c = VZVirtualMachineConfiguration()
        c.cpuCount = plan.cpus
        c.memorySize = plan.memoryBytes

        let platform = VZGenericPlatformConfiguration()
        if let data = Data(base64Encoded: i.config.machineIdB64), let mid = VZGenericMachineIdentifier(dataRepresentation: data) {
            platform.machineIdentifier = mid
        }
        c.platform = platform

        if let upgrade = i.upgrade {
            guard i.desktopMaintenance else { throw ProvisioningError.unsafeConfiguration }
            c.bootLoader = upgrade.loader()
        } else {
            let boot = VZEFIBootLoader()
            boot.variableStore = VZEFIVariableStore(url: efiURL)
            c.bootLoader = boot
        }

        // Disk: conservative .cached + .fsync (M0 §7 open risk; see guest-image/tests/soak-disk.sh).
        let disk = try VZDiskImageStorageDeviceAttachment(url: diskURL, readOnly: false,
                                                          cachingMode: .cached, synchronizationMode: .fsync)
        c.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]

        // Network: exactly one NIC. fixed_node / offline: bound to the gateway socketpair — no NAT, no
        // bridge, no fallback. host_direct (explicit user choice, 未隔离 IP): one VZNAT NIC, nothing else.
        let nic = VZVirtioNetworkDeviceConfiguration()
        if i.desktopMaintenance {
            guard i.network == .offline, i.gatewayFD == nil else {
                throw IsolationError(description: "桌面应用维护环境不得附加网卡")
            }
            c.networkDevices = []
        } else {
            switch (i.network, i.gatewayFD) {
            case (.fixedNode, let fd?), (.offline, let fd?):
                nic.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: FileHandle(fileDescriptor: fd, closeOnDealloc: false))
            case (.hostDirect, nil):
                nic.attachment = VZNATNetworkDeviceAttachment()
            default:
                throw IsolationError(description: "网络隔离校验失败：\(i.network.rawValue) 模式网卡参数不匹配")
            }
            if let mac = VZMACAddress(string: i.config.macAddress) { nic.macAddress = mac }
            c.networkDevices = [nic]
        }

        let gpu = VZVirtioGraphicsDeviceConfiguration()
        gpu.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: Int(i.displayPixels.width),
                                                              heightInPixels: Int(i.displayPixels.height))]
        c.graphicsDevices = [gpu]
        c.keyboards = [VZUSBKeyboardConfiguration()]
        c.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]

        c.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        c.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

        // Shared project folders: one virtiofs tag, one directory per folder under /mnt/share.
        let fs = VZVirtioFileSystemDeviceConfiguration(tag: shareTag)
        let folders = share(for: i.desktopMaintenance ? [] : i.config.sharedFolders, dataRoot: i.paths.root.path)
        fs.share = folders.share
        if !i.desktopMaintenance {
            try ClaudeCacheStorage.prepareShare(in: i.paths)
            let claude = VZVirtioFileSystemDeviceConfiguration(tag: claudeCacheTag)
            claude.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: i.paths.claudeCacheDir, readOnly: true))
            c.directorySharingDevices = [fs, claude]
        }
        if let guestBinDir = i.guestBinDir {
            let guestBin = VZVirtioFileSystemDeviceConfiguration(tag: "cchbin")
            guestBin.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: guestBinDir, readOnly: true))
            c.directorySharingDevices.append(guestBin)
            if i.colorScheme == .dark, !i.desktopMaintenance {
                let dark = VZVirtioFileSystemDeviceConfiguration(tag: darkMarkerTag)
                dark.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: guestBinDir, readOnly: true))
                c.directorySharingDevices.append(dark)
            }
        }
        var pluginRoot: PluginArtifactStore.ShareRoot?
        var pluginDeviceUnavailableReason: PluginDeviceUnavailableReason?
        if !i.desktopMaintenance, i.config.network == .fixedNode, i.network == .fixedNode,
           i.config.proxy?.isPendingBinding == false {
            do {
                let root = try PluginArtifactStore.prepareShare(in: i.paths)
                let plugins = VZVirtioFileSystemDeviceConfiguration(tag: pluginTag)
                plugins.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: root.url, readOnly: true))
                guard root.isStillInPlace(in: i.paths) else { throw PluginStoreError.storeUnavailable }
                c.directorySharingDevices.append(plugins)
                pluginRoot = root
            } catch {
                pluginDeviceUnavailableReason = .storeUnavailable
                logPluginStoreUnavailable()
            }
        }
        var desktopShare: DesktopArtifactStore.ShareRoot?
        var desktopMetadata: DesktopAppMetadataShare?
        if let desktopDisk, desktopDisk == i.authorizedDesktopDisk, !i.desktopMaintenance,
           attachesDesktop(config: i.config, mode: i.network),
           let diskID = i.config.desktopDiskID,
           let root = try? DesktopArtifactStore.prepareShare(in: i.paths),
           let metadata = try? DesktopAppMetadataShare(paths: i.paths, diskID: diskID), metadata.isStillInPlace() {
            let desktop = VZVirtioFileSystemDeviceConfiguration(tag: desktopTag)
            desktop.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: root.url, readOnly: true))
            c.directorySharingDevices.append(desktop)
            let meta = VZVirtioFileSystemDeviceConfiguration(tag: desktopMetadataTag)
            meta.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: metadata.url, readOnly: true))
            c.directorySharingDevices.append(meta)
            desktopShare = root
            desktopMetadata = metadata
        }
        if i.network == .hostDirect {
            let marker = i.paths.accountDir(id).appendingPathComponent(natMarkerDirectoryName, isDirectory: true)
            try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o500])
            let m = VZVirtioFileSystemDeviceConfiguration(tag: natMarkerTag)
            m.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: marker, readOnly: true))
            c.directorySharingDevices.append(m)
        }

        // hvc0 → console.log (readiness markers, kernel messages). Output only.
        if let upgrade = i.upgrade {
            try upgrade.isolate(c)
        } else if let serial = Self.makeConsoleSerialPort(logURL: i.consoleLog) {
            c.serialPorts = [serial]
        }
        // Deliberately no SPICE agent / clipboard port (M0: SPICE always syncs the system pasteboard).

        return Built(config: c, rejected: folders.rejected, namedPins: folders.namedPins,
                     pluginShareRoot: pluginRoot, pluginDeviceUnavailableReason: pluginDeviceUnavailableReason,
                     desktopShareRoot: desktopShare, desktopMetadata: desktopMetadata, desktopDisk: desktopDisk)
    }

    /// Creates/truncates `console.log` and wraps it in a virtio serial port. Logs an explicit warning
    /// instead of silently swallowing failures so boot-diagnosis regressions remain observable.
    static func makeConsoleSerialPort(
        logURL: URL,
        logWarning: (String) -> Void = { NSLog("%@", $0) }
    ) -> VZVirtioConsoleDeviceSerialPortConfiguration? {
        guard FileManager.default.createFile(atPath: logURL.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            logWarning("cchouse: console serial log could not be created (errno \(errno)); boot diagnostics unavailable")
            return nil
        }
        do {
            let out = try FileHandle(forWritingTo: logURL)
            do {
                try out.truncate(atOffset: 0)
            } catch {
                try? out.close()
                throw error
            }
            let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
            serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: out)
            return serial
        } catch {
            logWarning("cchouse: console serial log could not be prepared (\(error.localizedDescription)); boot diagnostics unavailable")
            return nil
        }
    }

    static func attachesDesktop(config: AccountConfig, mode: NetworkMode) -> Bool {
        guard config.network == mode else { return false }
        return mode == .hostDirect || (mode == .fixedNode && config.proxy?.isPendingBinding == false)
    }

    /// Defense in depth: exactly one NIC, no console devices. `fixed_node` / `offline` must have the
    /// gateway file-handle NIC and no NAT anywhere; only the explicit `host_direct` branch may carry one
    /// VZNAT NIC.
    static func assertIsolation(_ c: VZVirtualMachineConfiguration, mode: NetworkMode = .fixedNode,
                                desktopMaintenance: Bool = false) throws {
        let nics = c.networkDevices.map(\.attachment)
        let ok: Bool
        switch (mode, desktopMaintenance) {
        case (.offline, true):
            let tags = c.directorySharingDevices.compactMap { ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag }
            ok = nics.isEmpty && tags.allSatisfy { $0 == "cchbin" }
        case (_, true):
            ok = false
        case (.fixedNode, false), (.offline, false):
            ok = nics.count == 1 && nics[0] is VZFileHandleNetworkDeviceAttachment && !nics.contains { $0 is VZNATNetworkDeviceAttachment }
                && !c.directorySharingDevices.contains { ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag == natMarkerTag }
        case (.hostDirect, false):
            ok = nics.count == 1 && nics[0] is VZNATNetworkDeviceAttachment
        }
        guard ok, c.consoleDevices.isEmpty else {
            throw IsolationError(description: mode == .hostDirect ? "网络校验失败：本机网络模式只允许一张 NAT 网卡" : "网络隔离校验失败：只允许一张网关网卡")
        }
    }

    /// Every boot and every hot-mount re-verifies each folder right before handing it to VZ:
    /// `FolderPolicy.pin` opens the directory (O_DIRECTORY|O_NOFOLLOW), checks volume and st_ino against
    /// the approval, takes the kernel's path via F_GETPATH and re-runs FolderPolicy's system-volume
    /// and sensitive-directory checks, including vnode ancestry across firmlink spellings.
    ///
    /// VZ API boundary: `VZSharedDirectory` only accepts a URL, and the framework opens that path
    /// itself — an fd cannot be handed over. So the share is built from the *kernel* path of the
    /// verified fd (not the stored string), and the caller keeps every `PinnedFolder` open for as long
    /// as the share is live: the approved inode stays referenced (its st_ino can't be recycled by a
    /// recreated directory), and `AccountRuntime` re-checks `isStillInPlace` after VZ has attached
    /// and on every hot-mount, dropping any folder that was renamed or replaced in between.
    static func share(for folders: [AccountConfig.SharedFolder], dataRoot: String,
                      extra: [String: VZSharedDirectory] = [:]) -> Share {
        var dirs = extra
        var rejected: Rejected = []
        var pins: [String: PinnedFolder] = [:]
        for f in folders {
            do {
                guard AttachCwd.validComponent(f.shareName), !AttachCwd.containsReservedShare(f.hostPath) else {
                    throw RuntimeError("共享目录使用了保留名称")
                }
                let pin = try FolderPolicy.pin(f, dataRoot: dataRoot)
                dirs[f.shareName] = VZSharedDirectory(url: URL(fileURLWithPath: pin.path, isDirectory: true), readOnly: f.readOnly)
                pins[f.shareName] = pin
            } catch FolderCheckError.missing {
                continue // folder temporarily gone (unmounted volume): just not shared
            } catch {
                rejected.append((f, "\(error)"))
            }
        }
        return Share(share: VZMultipleDirectoryShare(directories: dirs), rejected: rejected, namedPins: pins)
    }
}

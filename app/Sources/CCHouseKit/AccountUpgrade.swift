import CCHCore
import Foundation
import os
import Virtualization

/// A delta is tied to a specific signed recipe. A future recipe needs its own
/// package/file audit before it can claim a new effective ID.
struct AccountUpgrade: Sendable {
    enum Outcome: Error { case modified, blocked(UInt32?), guestSpace(Int) }

    static func failureMessage(_ error: Error) -> String {
        switch error {
        case ComponentDownloader.Failure.insufficientDiskSpace(let required, let available) where required > available:
            return "Mac 空间不足，还需 \((required - available - 1) / 1_000_000_000 + 1) GB"
        case Outcome.guestSpace(let gb):
            return "环境磁盘空间不足，还需 \(gb) GB"
        case is URLError, ComponentDownloader.Failure.sourcesExhausted(_):
            return "更新组件下载失败，请检查网络后重新启动"
        default:
            return "此环境无法自动更新，已保留原状。请重新启动环境。"
        }
    }

    /// Serial input is untrusted. Keep only known milestones for the latest
    /// attempt, never the raw console, guest paths or subprocess output.
    final class Log: Sendable {
        private static let allowed: Set<String> = [
            "isolation-network", "isolation-mounts", "isolation-services", "isolation-sessions",
            "disk-short-1", "disk-short-2", "paths", "packages", "chromium", "chromium-common",
            "apt-plan", "apt-install", "apt-check", "files", "services", "verify", "sync"
        ]
        private let steps = OSAllocatedUnfairLock(initialState: [String]())

        static func parseManagedPathIndex(_ step: String) -> Int? {
            guard step.hasPrefix("path-") else { return nil }
            let suffix = step.dropFirst(5)
            guard !suffix.isEmpty, suffix.first != "0", let idx = Int(suffix),
                  idx >= 1, idx <= AccountUpgrade.managedUpgradePaths.count else { return nil }
            return idx
        }

        func record(_ step: String) {
            guard Self.allowed.contains(step) || Self.parseManagedPathIndex(step) != nil else { return }
            steps.withLock { if $0.count < 96 { $0.append(step) } }
        }

        var shortfall: Int? {
            switch steps.withLock({ $0.last }) {
            case "disk-short-1": 1
            case "disk-short-2": 2
            default: nil
            }
        }

        func save(paths: CCHPaths, id: AccountID, result: ProvisioningResult?) {
            var lines = steps.withLock { $0.map { "CCH-STEP " + $0 } }
            if let result {
                if result.sawCompletionMarker { lines.append("CCH-PROVISIONED") }
                if let code = result.scriptExitCode { lines.append("CCH-SCRIPT-EXIT \(code)") }
                lines.append(result.didShutDownCleanly ? "shutdown clean" : "shutdown failed")
            } else {
                lines.append("maintenance interrupted")
            }
            let data = Data((lines.joined(separator: "\n") + "\n").utf8)
            do {
                guard let root = try PluginDirectory.openTrustedRoot(paths.root),
                      let accounts = try root.openDirectory(paths.accountsDir.lastPathComponent),
                      let account = try accounts.openDirectory(id.rawValue) else { return }
                let logs = try account.openDirectory(paths.logsDir(id).lastPathComponent)
                    ?? account.ensureDirectory(paths.logsDir(id).lastPathComponent, mode: 0o700)
                try logs.writePrivate(data, to: "upgrade.log")
            } catch {
                NSLog("cchouse: upgrade diagnostic log could not be saved")
            }
        }
    }

    /// Single Swift source of truth for the 1-based managed path list matching
    /// `guest-image/cchbin/cch-upgrade`'s `(*managed_files(user), *DIRECTORIES, *LINKS)`.
    /// Verified against `cch-upgrade` by `ArchContractsAndCoverageTests`.
    static let managedUpgradePaths: [String] = [
        "/usr/local/bin/cch-chromium",
        "/usr/local/bin/cch-x-session",
        "/usr/local/bin/cch-ime-bridge",
        "/usr/local/bin/cch-desktop-session-probe",
        "/usr/local/bin/cch-desktop-shutdown",
        "/usr/local/bin/cch-desktop-package",
        "/usr/local/bin/cch-desktop-client",
        "/usr/local/bin/cch-normal-boot",
        "/etc/systemd/system/cch-desktop-shutdown.service",
        "/etc/systemd/system/cch-guestd.service",
        "/etc/systemd/system/getty@tty1.service.d/90-cch-normal.conf",
        "/etc/systemd/system/ssh.service.d/90-cch-normal.conf",
        "/etc/systemd/system/cch-ssh-hostkeys.service.d/90-cch-normal.conf",
        "/etc/systemd/system/cch-desktop-shutdown.service.d/90-cch-normal.conf",
        "/etc/systemd/user/gnome-keyring-daemon.service.d/90-cch-desktop.conf",
        "/etc/systemd/user/xdg-desktop-portal.service.d/90-cch-desktop.conf",
        "/etc/systemd/user/xdg-desktop-portal-gtk.service.d/90-cch-desktop.conf",
        "/etc/systemd/user/xdg-document-portal.service.d/90-cch-desktop.conf",
        "/etc/systemd/user/xdg-permission-store.service.d/90-cch-desktop.conf",
        "/etc/systemd/user/app.slice.d/90-cch-desktop.conf",
        "/etc/systemd/logind.conf.d/zz-cch-desktop.conf",
        "/usr/local/share/applications/cch-desktop.desktop",
        "/etc/xdg/mimeapps.list",
        "/etc/xdg/xdg-desktop-portal/openbox-portals.conf",
        "/usr/sbin/policy-rc.d",
        "/home/claude/.config/openbox-mimeapps.list",
        "/home/claude/.config/openbox/rc.xml",
        "/home/claude/.config/openbox/autostart",
        "/home/claude/.bash_profile",
        "/home/claude/.xinitrc",
        "/mnt/cchapps",
        "/mnt/cchappmeta",
        "/etc/xdg/autostart",
        "/usr/local/lib/cchouse/desktop-bin",
        "/usr/local/bin/cch-desktop-browser",
        "/usr/local/lib/cchouse/desktop-bin/xdg-open",
    ]

    static func modifiedUpgradePaths(from steps: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for step in steps {
            if let idx = Log.parseManagedPathIndex(step) {
                let path = managedUpgradePaths[idx - 1]
                if seen.insert(path).inserted { result.append(path) }
            }
        }
        if result.isEmpty, steps.contains(where: { $0 == "chromium" || $0 == "chromium-common" }) {
            result.append("系统软件包（chromium）")
        }
        return result
    }

    let manifest: RuntimeManifest
    let paths: CCHPaths
    let id: AccountID

    static func packages(in manifest: RuntimeManifest) -> [DebPackage] {
        manifest.debPackages.filter { ["chromium", "chromium-common"].contains($0.name) }
    }

    // The original .114 disk keeps its kernel and system libraries. Its full
    // maintenance transaction can only earn the last compatible Desktop ID.
    static let legacyDiskID = "ce0c2ad221ee120f23f0e4724d2acf943a8a060c97456d43e8d63fbb2fe06c0c"
    static let december26DiskID = "d7d1fd718847538db8720e9dd029fd47b54961b349f83d7e8500d6806afdf80e"

    static func systemTarget(for config: AccountConfig, manifest: RuntimeManifest) -> String? {
        guard config.needsSystemUpgrade(to: manifest.diskID), supports(manifest) else { return nil }
        return manifest.diskID == december26DiskID ? legacyDiskID : manifest.diskID
    }

    static func supports(_ manifest: RuntimeManifest) -> Bool {
        // These recipes share the same desktop delta. Existing accounts keep their initrd.
        let packages = packages(in: manifest)
        if manifest.manifestVersion == "13.20261226.1" {
            guard manifest.diskID == december26DiskID,
                  packages.allSatisfy({ $0.version == "156.0.8078.159-1~deb13u1" }) else { return false }
        } else {
            guard ["13.20261211.1", "13.20261213.1", "13.20261215.1", "13.20261221.1"].contains(manifest.manifestVersion),
                  manifest.diskID != december26DiskID else { return false }
        }
        return packages.count == 2
            && Set(packages.map(\.name)) == ["chromium", "chromium-common"]
            && packages.allSatisfy { $0.arch == "arm64" }
    }

    var packages: [DebPackage] { Self.packages(in: manifest) }

    var browserTarget: String? {
        let pair = packages
        guard pair.count == 2, Set(pair.map(\.name)) == ["chromium", "chromium-common"],
              pair.allSatisfy({ $0.arch == "arm64" && $0.version == pair[0].version }) else { return nil }
        return pair[0].version
    }

    /// dpkg writes Package first. Only decode the two matching paragraphs.
    static func installedPair(_ status: Data) -> String? {
        let separator = Data("\n\n".utf8)
        var versions = Set<String>()
        for name in ["chromium", "chromium-common"] {
            let header = Data("Package: \(name)\n".utf8)
            guard let match = status.range(of: header),
                  match.lowerBound == 0 || status[..<match.lowerBound].suffix(2) == separator,
                  status.range(of: header, in: match.upperBound..<status.endIndex) == nil else { return nil }
            let end = status.range(of: separator, in: match.upperBound..<status.endIndex)?.lowerBound ?? status.endIndex
            guard end - match.upperBound < 64 << 10,
                  let text = String(data: status[match.upperBound..<end], encoding: .utf8) else { return nil }
            let fields = text.split(separator: "\n")
            let values = fields.filter { $0.hasPrefix("Version: ") }
            guard fields.contains("Status: install ok installed"), fields.contains("Architecture: arm64"),
                  values.count == 1 else { return nil }
            let version = values[0].dropFirst("Version: ".count)
            guard (1...128).contains(version.utf8.count),
                  version.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-+:~".contains($0)) }) else { return nil }
            versions.insert(String(version))
        }
        return versions.count == 1 ? versions.first : nil
    }

    struct Block: Codable {
        let inode: UInt32?
        let condition: Data
    }

    private struct Attempt: Codable {
        let update: AccountTxn.BrowserUpdate
        let date: Date
        let block: Block?
    }

    /// Arm before maintenance so interruption also backs off across app launches.
    func browserAttempt(_ update: AccountTxn.BrowserUpdate, record: Bool, now: Date = Date(),
                        block: Block? = nil, condition: ((UInt32?) throws -> Data)? = nil) throws -> Bool {
        guard let root = try PluginDirectory.openTrustedRoot(paths.root),
              let accounts = try root.openDirectory(paths.accountsDir.lastPathComponent),
              let account = try accounts.openDirectory(id.rawValue) else { return false }
        let name = "browser-attempt.json"
        if block == nil, let data = try account.readPrivate(name, limit: 1024),
           let last = try? JSONDecoder().decode(Attempt.self, from: data), last.update == update {
            if let reason = last.block {
                let current = try condition?(reason.inode) ?? LinuxBootFiles.browserCondition(on: paths.disk(id), inode: reason.inode)
                if current == reason.condition { return false }
            } else if (0..<86400).contains(now.timeIntervalSince(last.date)) { return false }
        }
        if record {
            try account.writePrivate(JSONEncoder().encode(Attempt(update: update, date: now, block: block)), to: name)
        }
        return true
    }

    static let foregroundRetryDelays: [Duration] = [.seconds(2), .seconds(5)]

    @MainActor
    func preparePackages(using downloader: any ComponentDownloaderProtocol,
                         retryDelays: [Duration] = AccountUpgrade.foregroundRetryDelays,
                         downloadsAllowed: () -> Bool) async throws -> Bool {
        var delays = retryDelays.makeIterator()
        while true {
            try Task.checkCancellation()
            do {
                return try await downloader.prepareUpgradePackages(self, allowDownload: downloadsAllowed())
            } catch {
                guard BaseSetup.isRetryableBackgroundDownloadError(error), let delay = delays.next() else { throw error }
                try await Task.sleep(for: delay)
            }
        }
    }

    func checkSpace() throws {
        // CoW growth, guest scratch, extracted kernel/initrd and staging overhead.
        let available = try ComponentDownloader.availableBytes(at: paths.disk(id))
        guard available >= 2 << 30 else {
            throw ComponentDownloader.Failure.insufficientDiskSpace(required: 2 << 30, available: available)
        }
    }

    // cch-upgrade checks every non-browser package during full maintenance.
    // Never substitute the new template's package table or skip that check.
    func maintenanceManifest(resources: URL, browserOnly: Bool) throws -> RuntimeManifest {
        guard !browserOnly, manifest.diskID == Self.december26DiskID else { return manifest }
        let bytes = try Data(contentsOf: resources.appendingPathComponent("legacy-runtime.json"))
        guard DesktopAppRules.digest(bytes) == "a7b44f495239d7dab1d3f09e107a2e78c2d4d6446d89e462c4cfb5eb00b17d8c" else {
            throw ProvisioningError.invalidComponents
        }
        let legacy = try JSONDecoder().decode(RuntimeManifest.self, from: bytes)
        try legacy.validate()
        guard legacy.diskID == Self.legacyDiskID, Self.packages(in: legacy) == packages else {
            throw ProvisioningError.invalidComponents
        }
        return legacy
    }

    func stage(in directory: URL, browser: AccountTxn.BrowserUpdate? = nil) async throws -> Boot {
        try Task.checkCancellation()
        try manifest.validate()
        let fm = FileManager.default
        guard let resources = Bundle.main.resourceURL else { throw ProvisioningError.invalidComponents }
        let bin = directory.appendingPathComponent("cchbin", isDirectory: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        try fm.copyItem(at: resources.appendingPathComponent("cch-upgrade"), to: bin.appendingPathComponent("cch-guestd"))
        try fm.copyItem(at: resources.appendingPathComponent("guest-files"), to: bin.appendingPathComponent("files"))
        let recipe = try maintenanceManifest(resources: resources, browserOnly: browser != nil)
        try FileOps.writeAtomically(JSONEncoder().encode(recipe), to: bin.appendingPathComponent("runtime-manifest.json"))
        if let browser {
            guard browser.supported, browser.target == browserTarget else { throw ProvisioningError.invalidComponents }
            try FileOps.writeAtomically(JSONEncoder().encode(browser), to: bin.appendingPathComponent("browser-update.json"))
        }
        for package in packages {
            try LocalProvisioner.stage(paths.downloadsSHA256Dir.appendingPathComponent(package.sha256),
                                       at: bin.appendingPathComponent(package.sha256 + ".deb"),
                                       size: package.sizeBytes, sha256: package.sha256, mode: 0o644)
        }
        return try Boot(files: LinuxBootFiles.extract(from: paths.disk(id), to: directory), bin: bin, browserOnly: browser != nil)
    }

    struct Boot: Sendable {
        let files: LinuxBootFiles
        let bin: URL
        let pipe = Pipe()
        var browserOnly = false

        func loader() -> VZLinuxBootLoader {
            let boot = VZLinuxBootLoader(kernelURL: files.kernel)
            boot.initialRamdiskURL = files.initrd
            let masks = ["systemd-networkd-wait-online", "serial-getty@hvc0", "getty@tty1", "ssh", "cch-ssh-hostkeys"]
            boot.commandLine = "root=PARTUUID=\(files.partitionID.uuidString.lowercased()) ro console=hvc0 "
                + masks.map { "systemd.mask=\($0).service" }.joined(separator: " ")
            if browserOnly { boot.commandLine += " cch.browser_update=1" }
            return boot
        }

        func isolate(_ config: VZVirtualMachineConfiguration) throws {
            config.socketDevices = []
            config.graphicsDevices = []
            config.keyboards = []
            config.pointingDevices = []
            let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
            serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: pipe.fileHandleForWriting)
            config.serialPorts = [serial]
            guard config.bootLoader is VZLinuxBootLoader, config.networkDevices.isEmpty,
                  config.storageDevices.count == 1, config.directorySharingDevices.count == 1,
                  let fs = config.directorySharingDevices.first as? VZVirtioFileSystemDeviceConfiguration,
                  fs.tag == "cchbin", let share = fs.share as? VZSingleDirectoryShare,
                  share.directory.isReadOnly, share.directory.url.path == bin.path else {
                throw ProvisioningError.unsafeConfiguration
            }
        }
    }
}

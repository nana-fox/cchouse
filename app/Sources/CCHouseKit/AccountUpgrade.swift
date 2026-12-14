import CCHCore
import Foundation
import os
import Virtualization

/// A delta is tied to a specific signed recipe. A future recipe needs its own
/// package/file audit before it can claim a new effective ID.
struct AccountUpgrade: Sendable {
    enum Outcome: Error { case modified, guestSpace(Int) }

    static func failureMessage(_ error: Error) -> String {
        switch error {
        case ComponentDownloader.Failure.insufficientDiskSpace(let required, let available) where required > available:
            return "Mac 空间不足，还需 \((required - available - 1) / 1_000_000_000 + 1) GB"
        case Outcome.guestSpace(let gb):
            return "账号磁盘空间不足，还需 \(gb) GB"
        case is URLError, ComponentDownloader.Failure.sourcesExhausted(_):
            return "更新组件下载失败，请检查网络后重新启动"
        default:
            return "此账号无法自动更新，已保留原环境。请重新启动账号。"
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

        func record(_ step: String) {
            guard Self.allowed.contains(step) || step.wholeMatch(of: #/path-([1-9]|[12][0-9]|3[0-6])/#) != nil else { return }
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

    let manifest: RuntimeManifest
    let paths: CCHPaths
    let id: AccountID

    static func packages(in manifest: RuntimeManifest) -> [DebPackage] {
        manifest.debPackages.filter { ["chromium", "chromium-common"].contains($0.name) }
    }

    static func supports(_ manifest: RuntimeManifest) -> Bool {
        // Both recipes use the same desktop delta. Existing accounts keep their initrd.
        let packages = packages(in: manifest)
        return ["13.20261211.1", "13.20261213.1"].contains(manifest.manifestVersion) && packages.count == 2
            && Set(packages.map(\.name)) == ["chromium", "chromium-common"]
            && packages.allSatisfy { $0.arch == "arm64" }
    }

    var packages: [DebPackage] { Self.packages(in: manifest) }

    var supported: Bool { Self.supports(manifest) }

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

    func stage(in directory: URL) async throws -> Boot {
        try Task.checkCancellation()
        try manifest.validate()
        let fm = FileManager.default
        guard let resources = Bundle.main.resourceURL else { throw ProvisioningError.invalidComponents }
        let bin = directory.appendingPathComponent("cchbin", isDirectory: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        try fm.copyItem(at: resources.appendingPathComponent("cch-upgrade"), to: bin.appendingPathComponent("cch-guestd"))
        try fm.copyItem(at: resources.appendingPathComponent("guest-files"), to: bin.appendingPathComponent("files"))
        try FileOps.writeAtomically(JSONEncoder().encode(manifest), to: bin.appendingPathComponent("runtime-manifest.json"))
        for package in packages {
            try LocalProvisioner.stage(paths.downloadsSHA256Dir.appendingPathComponent(package.sha256),
                                       at: bin.appendingPathComponent(package.sha256 + ".deb"),
                                       size: package.sizeBytes, sha256: package.sha256, mode: 0o644)
        }
        return try Boot(files: LinuxBootFiles.extract(from: paths.disk(id), to: directory), bin: bin)
    }

    struct Boot: Sendable {
        let files: LinuxBootFiles
        let bin: URL
        let pipe = Pipe()

        func loader() -> VZLinuxBootLoader {
            let boot = VZLinuxBootLoader(kernelURL: files.kernel)
            boot.initialRamdiskURL = files.initrd
            let masks = ["systemd-networkd-wait-online", "serial-getty@hvc0", "getty@tty1", "ssh", "cch-ssh-hostkeys"]
            boot.commandLine = "root=PARTUUID=\(files.partitionID.uuidString.lowercased()) ro console=hvc0 "
                + masks.map { "systemd.mask=\($0).service" }.joined(separator: " ")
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

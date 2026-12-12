import CCHCore
import Foundation
import Virtualization

/// A delta is tied to a specific signed recipe. A future recipe needs its own
/// package/file audit before it can claim a new effective ID.
struct AccountUpgrade: Sendable {
    enum Outcome: Error { case modified }

    let manifest: RuntimeManifest
    let paths: CCHPaths
    let id: AccountID

    private var packages: [DebPackage] {
        manifest.debPackages.filter { ["chromium", "chromium-common"].contains($0.name) }
    }

    func ready() -> Bool {
        manifest.manifestVersion == "13.20261211.1" && packages.count == 2
            && packages.allSatisfy { FileManager.default.fileExists(atPath: paths.downloadsSHA256Dir.appendingPathComponent($0.sha256).path) }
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

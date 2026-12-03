import CCHCore
import CryptoKit
import Darwin
import Foundation
import Virtualization

/// Runs the production installer and setup routing from the packaged app, always in a scratch root.
@MainActor
enum ReleaseBaseSmoke {
    private enum Scenario: String { case fresh, outdated, retain }

    static func run(arguments: [String]) throws {
        guard arguments.count == 2, let scenario = Scenario(rawValue: arguments[1]), let pin = BaseSetup.officialSHA256 else {
            throw BaseInstaller.Failure("release-base-smoke requires the bundled archive pin, archive path and fresh|outdated|retain")
        }
        var template = Array("/tmp/cch-base-smoke.XXXXXX".utf8CString)
        let root = try template.withUnsafeMutableBufferPointer { buffer in
            guard let path = mkdtemp(buffer.baseAddress!) else {
                throw BaseInstaller.Failure("unable to create release smoke root")
            }
            return URL(fileURLWithPath: String(cString: path), isDirectory: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        guard !store.baseAvailable else { throw BaseInstaller.Failure("smoke root must start empty") }

        let archive = URL(fileURLWithPath: arguments[0])
        switch scenario {
        case .fresh:
            try verifyRoute(paths, expected: .downloadBase)
            let release = try install(archive, pin: pin, store: store)
            try verifyRoute(paths, expected: .downloadClaude)
            print("PASS clean base install: \(release.version)")
        case .outdated:
            try seedOutdatedBase(store)
            try requireOutdatedSource(store)
            try verifyRoute(paths, expected: .none, title: "需要更新运行环境")
            let oldHash = store.baseInfo.diskSHA256
            let release = try install(archive, pin: pin, store: store)
            guard oldHash != release.diskSHA256 else {
                throw BaseInstaller.Failure("outdated scenario did not replace the source disk")
            }
            try verifyRoute(paths, expected: .downloadClaude)
            print("PASS outdated base prompts for update and is replaced: \(release.version)")
        case .retain:
            // Seed a prior installation from the exact published archive, including its original manifest.
            let release = try install(archive, pin: pin, store: store)
            let before = try FolderPolicy.inspect(paths.baseDir.path)
            let manifest = try Data(contentsOf: paths.baseManifest)
            try verifyRetainedAccount(paths, store: store)
            guard try FolderPolicy.inspect(paths.baseDir.path) == before,
                  try Data(contentsOf: paths.baseManifest) == manifest, store.baseArchiveSHA256 == pin else {
                throw BaseInstaller.Failure("startup modified the already-installed official base")
            }
            print("PASS existing official base remains in place: \(release.version)")
        }
    }

    static func requireOutdatedSource(_ store: AccountStore) throws {
        guard store.baseAvailable, store.baseInfo.diskSHA256 != nil,
              !store.baseCapabilities.isSuperset(of: BaseManifest.required) else {
            throw BaseInstaller.Failure("upgrade smoke fixture must start with an outdated source")
        }
    }

    static func seedOutdatedBase(_ store: AccountStore) throws {
        let paths = store.paths
        let diskSize: UInt64 = 64 << 20
        let efi = Data(repeating: 0, count: 512)
        try Data().write(to: paths.baseDisk)
        let raw = try FileHandle(forWritingTo: paths.baseDisk)
        defer { try? raw.close() }
        // Sector-aligned raw medium with an empty MBR and a sparse tail, without a guest OS.
        try raw.seek(toOffset: 510)
        try raw.write(contentsOf: Data([0x55, 0xAA]))
        try raw.truncate(atOffset: diskSize)
        try raw.synchronize()
        _ = try VZDiskImageStorageDeviceAttachment(url: paths.baseDisk, readOnly: true)
        let manifest: [String: Any] = [
            "version": "13.20261130.0800",
            "capabilities": ["share_bind", "display_scale", "netmode_dhcp"],
            "disk": ["sha256": try BaseInstaller(store: store).sha256(paths.baseDisk), "size_bytes": diskSize],
            "efi": ["sha256": SHA256.hash(data: efi).map { String(format: "%02x", $0) }.joined()],
        ]
        try efi.write(to: paths.baseEFI)
        try JSONSerialization.data(withJSONObject: manifest).write(to: paths.baseManifest)
    }

    private static func verifyRetainedAccount(_ paths: CCHPaths, store: AccountStore) throws {
        let id = AccountID("release-smoke")!
        _ = try store.create(id: id, displayName: "Release smoke", tier: .light, network: .offline,
                             node: nil, secret: nil, probe: nil)
        let disk = paths.disk(id)
        let config = paths.configFile(id)
        let installer = BaseInstaller(store: store)
        let beforeDisk = try installer.sha256(disk)
        let beforeConfig = try Data(contentsOf: config)
        let beforeIdentity = try FileManager.default.attributesOfItem(atPath: disk.path)[.systemFileNumber] as? NSNumber
        let model = try AppModel(paths: paths)
        defer { model.shutdownControl() }
        guard let account = model.selected, account.id == id, !model.baseNeedsSetup, !model.baseUpdateAvailable,
              !model.upgradeAvailable(account), model.tab == .overview,
              let beforeIdentity, try FileManager.default.attributesOfItem(atPath: disk.path)[.systemFileNumber] as? NSNumber == beforeIdentity,
              try installer.sha256(disk) == beforeDisk, try Data(contentsOf: config) == beforeConfig else {
            throw BaseInstaller.Failure("startup modified or prompted to upgrade an existing official-base account")
        }
    }

    private static func verifyRoute(_ paths: CCHPaths, expected action: SetupScreenSpec.AutoAction,
                                    title: String = "正在准备 cchouse", expectsOfficialUpdate: Bool = false) throws {
        let model = try AppModel(paths: paths)
        defer { model.shutdownControl() }
        let spec = SetupScreenSpec.derive(BaseSetupView.liveFacts(model).snapshot(.page))
        guard model.showsSetupPage, spec.title == title, spec.autoAction == action,
              model.baseUpdateAvailable == expectsOfficialUpdate || title == "需要更新运行环境" else {
            throw BaseInstaller.Failure("unexpected startup route: \(spec.title), \(spec.autoAction)")
        }
        guard spec.claudeStep == (action == .downloadClaude) else {
            throw BaseInstaller.Failure("unexpected Claude step for startup route")
        }
    }

    private static func install(_ archive: URL, pin: String, store: AccountStore) throws -> BaseManifest.Release {
        let release = try BaseInstaller(store: store).installArchive(archive, expectedSHA256: pin) { _ in }
        guard store.baseAvailable, store.baseArchiveSHA256 == pin, store.baseInfo.diskSHA256 == release.diskSHA256,
              store.baseCapabilities.isSuperset(of: BaseManifest.required) else {
            throw BaseInstaller.Failure("installed base failed smoke verification")
        }
        if let version = BaseSetup.officialVersion, release.version != version {
            throw BaseInstaller.Failure("installed base version differs from the bundled pin")
        }
        return release
    }
}

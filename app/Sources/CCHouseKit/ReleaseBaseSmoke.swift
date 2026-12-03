import CCHCore
import CryptoKit
import Darwin
import Foundation
import Virtualization

/// Runs the production installer and setup routing from the packaged app, always in a scratch root.
@MainActor
enum ReleaseBaseSmoke {
    private enum Scenario: String { case fresh, outdated, retain, previous }

    static func run(arguments: [String]) throws {
        guard arguments.count >= 2, let scenario = Scenario(rawValue: arguments[1]),
              arguments.count == (scenario == .previous ? 5 : 2), let pin = BaseSetup.officialSHA256 else {
            throw BaseInstaller.Failure("release-base-smoke requires the bundled archive pin, archive path and fresh|outdated|retain|previous")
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
            try verifyRoute(paths, expected: .none, outdated: true)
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
        case .previous:
            let previous = URL(fileURLWithPath: arguments[2])
            guard let previousPin = BaseManifest.normalizeSHA256(arguments[3]) else {
                throw BaseInstaller.Failure("missing previous official archive SHA-256")
            }
            try verifyPreviousBase(paths, store: store, previous: previous, previousPin: previousPin,
                                   previousVersion: arguments[4], current: archive, currentPin: pin)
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

    private static func verifyPreviousBase(_ paths: CCHPaths, store: AccountStore, previous: URL,
                                           previousPin: String, previousVersion: String,
                                           current: URL, currentPin: String) throws {
        let old = try BaseInstaller(store: store).installArchive(previous, expectedSHA256: previousPin) { _ in }
        guard old.version == previousVersion, store.baseArchiveSHA256 == previousPin else {
            throw BaseInstaller.Failure("previous archive did not match the previous release pin")
        }
        let baseBefore = try FolderPolicy.inspect(paths.baseDir.path)
        let manifestBefore = try Data(contentsOf: paths.baseManifest)
        let needsUpdate = previousPin != currentPin
        try verifyRetainedAccount(paths, store: store, expectsUpdate: needsUpdate) {
            if needsUpdate {
                _ = try install(current, pin: currentPin, store: store)
            }
        }
        if !needsUpdate {
            guard try FolderPolicy.inspect(paths.baseDir.path) == baseBefore,
                  try Data(contentsOf: paths.baseManifest) == manifestBefore,
                  store.baseArchiveSHA256 == previousPin else {
                throw BaseInstaller.Failure("startup replaced the previous official base despite a matching pin")
            }
        }
        print("PASS previous official base: \(needsUpdate ? "updated" : "retained")")
    }

    private static func verifyRetainedAccount(_ paths: CCHPaths, store: AccountStore,
                                              expectsUpdate: Bool = false, update: () throws -> Void = {}) throws {
        let id = AccountID("release-smoke")!
        _ = try store.create(id: id, displayName: "Release smoke", tier: .light, network: .offline,
                             node: nil, secret: nil, probe: nil)
        let installer = BaseInstaller(store: store)
        let files = [paths.configFile(id), paths.disk(id), paths.efi(id)]
        func fileNumber(_ url: URL) throws -> NSNumber {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let number = attributes[.systemFileNumber] as? NSNumber else {
                throw BaseInstaller.Failure("account fixture is missing a regular file")
            }
            return number
        }
        let before = try files.map { (try fileNumber($0), try installer.sha256($0)) }
        let model = try AppModel(paths: paths)
        defer { model.shutdownControl() }
        guard let account = model.selected, account.id == id, !model.baseNeedsSetup,
              model.baseUpdateAvailable == expectsUpdate, !model.upgradeAvailable(account), model.tab == .overview else {
            throw BaseInstaller.Failure("unexpected startup state for an account on the previous official base")
        }
        try update()
        model.refreshBase()
        guard !model.baseNeedsSetup, !model.baseUpdateAvailable, model.selected?.id == id else {
            throw BaseInstaller.Failure("unexpected state after checking the previous official base")
        }
        for (file, (identity, digest)) in zip(files, before) {
            guard try fileNumber(file) == identity, try installer.sha256(file) == digest else {
                throw BaseInstaller.Failure("base check modified existing account data")
            }
        }
    }

    private static func verifyRoute(_ paths: CCHPaths, expected action: SetupScreenSpec.AutoAction,
                                    outdated: Bool = false) throws {
        let model = try AppModel(paths: paths)
        defer { model.shutdownControl() }
        let spec = SetupScreenSpec.derive(BaseSetupView.liveFacts(model).snapshot(.page))
        guard model.showsSetupPage, model.baseOutdated == outdated, spec.autoAction == action else {
            throw BaseInstaller.Failure("unexpected startup route: \(spec.autoAction)")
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

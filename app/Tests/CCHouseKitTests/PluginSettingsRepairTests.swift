import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

/// Issue #346: a damaged or unreadable `plugins.json` must never be deleted as if it were missing.
final class PluginSettingsRepairTests: XCTestCase {
    private let account = AccountID("repair-account")!
    private let other = AccountID("repair-other")!
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
            while let child = enumerator?.nextObject() as? URL { _ = chmod(child.path, 0o700) }
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeStore() throws -> AccountStore {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try DataLayout.prepare(root)
        roots.append(root)
        let store = AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        try store.prepareDirectories()
        return store
    }

    @discardableResult
    private func seed(_ id: AccountID, in store: AccountStore, plugin: String? = "hello-http") throws -> AccountPluginSettings {
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: false)
        _ = try store.save(AccountConfig(id: id, displayName: "Repair", macAddress: "02:11:22:33:44:55",
                                         cpus: 2, memoryMiB: 2048, network: .fixedNode,
                                         proxy: .init(mode: "single", proto: "socks5", endpointLabel: id.rawValue,
                                                      keychainRef: AccountConfig.keychainRef(for: id)), machineIdB64: "AAAA"))
        try store.secrets.save(ProxySecret(exit: "socks5://192.0.2.1:1080"), for: id)
        var settings = AccountPluginSettings()
        if let plugin {
            settings.plugins[plugin] = .init(enabled: true)
            _ = try PluginSecrets(paths: store.paths).create(id, plugin: plugin, instance: settings.accountInstanceUUID)
        }
        try settings.write(id, in: store.paths)
        return settings
    }

    private func damage(_ id: AccountID, in store: AccountStore, claiming instance: UUID?) throws -> Data {
        let damaged = Data((instance.map {
            #"{"version":1,"account_instance_uuid":"\#($0)","plugins":{"hello-http":{"enabled":"yes"}}}"#
        } ?? "{").utf8)
        try FileOps.writeAtomically(damaged, to: store.paths.accountPluginsFile(id), mode: 0o600)
        return damaged
    }

    private func settingsBytes(_ id: AccountID, in store: AccountStore) throws -> Data {
        try Data(contentsOf: store.paths.accountPluginsFile(id))
    }

    private func damagedCopies(_ id: AccountID, in store: AccountStore) throws -> [Data] {
        let directory = store.paths.accountDir(id)
        return try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
            .filter { $0.hasPrefix("plugins.json.damaged-") }
            .map { try Data(contentsOf: directory.appendingPathComponent($0)) }
    }

    private func assertRefused(_ store: AccountStore, _ fault: PluginSettingsFault,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try store.delete(account), file: file, line: line) {
            XCTAssertEqual($0 as? PluginSettingsFault, fault, file: file, line: line)
        }
        XCTAssertNoThrow(try store.load(account), file: file, line: line)
        XCTAssertFalse(store.transactionPending(account), file: file, line: line)
    }

    // MARK: three cases

    func testInspectDistinguishesMissingPermissionAndDamage() throws {
        let store = try makeStore()
        let settings = try seed(account, in: store, plugin: nil)
        let file = store.paths.accountPluginsFile(account)
        XCTAssertEqual(AccountPluginSettings.inspect(account, in: store.paths), .available(settings))

        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(AccountPluginSettings.inspect(account, in: store.paths), .missing)
        XCTAssertEqual(AccountPluginSettings.read(account, in: store.paths), .missing)
        XCTAssertEqual(store.diagnosePluginSettings(account), .readable)

        let valid = try JSONEncoder().encode(settings)
        try FileOps.writeAtomically(valid, to: file, mode: 0o644)
        XCTAssertEqual(AccountPluginSettings.inspect(account, in: store.paths), .permissionDenied)
        if geteuid() != 0 {
            XCTAssertEqual(chmod(file.path, 0o000), 0)
            XCTAssertEqual(AccountPluginSettings.inspect(account, in: store.paths), .permissionDenied)
        }
        XCTAssertEqual(AccountPluginSettings.read(account, in: store.paths), .unreadable)
        XCTAssertEqual(store.diagnosePluginSettings(account), .permissionDenied)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        XCTAssertEqual(try settingsBytes(account, in: store), valid)

        for damaged in ["{", #"{"version":2}"#, String(decoding: valid, as: UTF8.self) + "{"] {
            try FileOps.writeAtomically(Data(damaged.utf8), to: file, mode: 0o600)
            XCTAssertEqual(AccountPluginSettings.inspect(account, in: store.paths), .corrupt(Data(damaged.utf8)))
            XCTAssertEqual(AccountPluginSettings.read(account, in: store.paths), .unreadable)
            XCTAssertEqual(try settingsBytes(account, in: store), Data(damaged.utf8))
        }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: store.paths.root.appendingPathComponent("elsewhere"))
        XCTAssertEqual(AccountPluginSettings.inspect(account, in: store.paths), .corrupt(nil))
        XCTAssertEqual(store.diagnosePluginSettings(account), .unprovable)
    }

    func testMissingSettingsDeleteNormally() throws {
        let store = try makeStore()
        try seed(account, in: store, plugin: nil)
        try FileManager.default.removeItem(at: store.paths.accountPluginsFile(account))
        try store.delete(account)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.accountDir(account).path))
        XCTAssertNil(try store.secrets.load(account))
    }

    func testPermissionDeniedRefusesDeleteAndKeepsEverything() throws {
        let store = try makeStore()
        let settings = try seed(account, in: store)
        let original = try settingsBytes(account, in: store)
        XCTAssertEqual(chmod(store.paths.accountPluginsFile(account).path, 0o644), 0)
        assertRefused(store, .permissionDenied)
        XCTAssertEqual(chmod(store.paths.accountPluginsFile(account).path, 0o600), 0)
        XCTAssertEqual(try settingsBytes(account, in: store), original)
        XCTAssertEqual(try PluginSecrets(paths: store.paths).load(account, plugin: "hello-http")?.accountInstanceUUID,
                       settings.accountInstanceUUID)
        XCTAssertNotNil(try store.secrets.load(account))
        XCTAssertEqual(try damagedCopies(account, in: store), [])
        // Restoring the permission is enough; nothing was rewritten meanwhile.
        try store.delete(account)
        XCTAssertNil(try PluginSecrets(paths: store.paths).load(account, plugin: "hello-http"))
    }

    func testDamagedSettingsWithForeignCredentialsAreNeverRepaired() throws {
        let store = try makeStore()
        let settings = try seed(account, in: store)
        let credentials = PluginSecrets(paths: store.paths)
        let foreign = UUID()
        _ = try credentials.create(account, plugin: "hello-two", instance: foreign)

        for claim in [nil, settings.accountInstanceUUID, foreign] {
            let damaged = try damage(account, in: store, claiming: claim)
            // Two instances hold credentials, so neither a claim nor its absence proves both are ours.
            XCTAssertEqual(store.diagnosePluginSettings(account), .unprovable)
            assertRefused(store, .unprovable)
            XCTAssertEqual(try settingsBytes(account, in: store), damaged)
        }
        XCTAssertEqual(try credentials.load(account, plugin: "hello-http")?.accountInstanceUUID, settings.accountInstanceUUID)
        XCTAssertEqual(try credentials.load(account, plugin: "hello-two")?.accountInstanceUUID, foreign)

        try credentials.uninstall(account, plugin: "hello-two")
        _ = try damage(account, in: store, claiming: nil)
        XCTAssertEqual(store.diagnosePluginSettings(account), .unprovable, "an unclaimed file cannot adopt a credential")
        let secret = try XCTUnwrap(store.paths.pluginSecret(account, pluginID: "hello-http"))
        try FileOps.writeAtomically(Data("{".utf8), to: secret, mode: 0o600)
        _ = try damage(account, in: store, claiming: settings.accountInstanceUUID)
        XCTAssertEqual(store.diagnosePluginSettings(account), .unprovable, "an unreadable credential has no proven owner")
        XCTAssertEqual(try Data(contentsOf: secret), Data("{".utf8))
        XCTAssertEqual(try damagedCopies(account, in: store), [])
    }

    // MARK: repair, then delete

    func testConfirmedRepairThenDeleteSweepsOnlyThisAccount() throws {
        let store = try makeStore()
        let settings = try seed(account, in: store)
        let neighbour = try seed(other, in: store)
        let credentials = PluginSecrets(paths: store.paths)
        let neighbourCredential = try credentials.load(other, plugin: "hello-http")
        let damaged = try damage(account, in: store, claiming: settings.accountInstanceUUID)

        assertRefused(store, .repairRequired)
        guard case .repairable(let repair) = store.diagnosePluginSettings(account) else {
            return XCTFail("the file's claim matches every credential of the account")
        }
        XCTAssertEqual(repair, .init(account: account, damaged: damaged, instance: settings.accountInstanceUUID))

        // A confirmation applies only to the bytes that were shown.
        let changed = try damage(account, in: store, claiming: nil)
        XCTAssertThrowsError(try store.repairPluginSettings(repair)) {
            XCTAssertEqual($0 as? PluginSettingsFault, .changed)
        }
        XCTAssertEqual(try settingsBytes(account, in: store), changed)
        try FileOps.writeAtomically(damaged, to: store.paths.accountPluginsFile(account), mode: 0o600)

        // Repair needs the account's own permit when one is held.
        let permit = try XCTUnwrap(store.reserve(.delete, for: account))
        XCTAssertThrowsError(try store.repairPluginSettings(repair))
        try store.repairPluginSettings(repair, owner: permit)
        XCTAssertEqual(AccountPluginSettings.inspect(account, in: store.paths),
                       .available(AccountPluginSettings(accountInstanceUUID: settings.accountInstanceUUID)))
        XCTAssertEqual(try damagedCopies(account, in: store), [damaged])
        XCTAssertEqual(try credentials.load(account, plugin: "hello-http")?.accountInstanceUUID, settings.accountInstanceUUID)

        try store.delete(account, owner: permit)
        store.release(permit)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.accountDir(account).path))
        XCTAssertNil(try credentials.load(account, plugin: "hello-http"))
        XCTAssertNil(try store.secrets.load(account))
        XCTAssertTrue(try credentials.load(other, plugin: "hello-http") == neighbourCredential)
        XCTAssertEqual(AccountPluginSettings.read(other, in: store.paths), .available(neighbour))
        XCTAssertNotNil(try store.secrets.load(other))
    }

    func testUnclaimedDamageWithoutCredentialsGetsAFreshInstance() throws {
        let store = try makeStore()
        let settings = try seed(account, in: store, plugin: nil)
        _ = try damage(account, in: store, claiming: nil)
        guard case .repairable(let repair) = store.diagnosePluginSettings(account) else {
            return XCTFail("no credential can be misattributed")
        }
        XCTAssertNil(repair.instance)
        try store.repairPluginSettings(repair)
        guard case .available(let repaired) = AccountPluginSettings.read(account, in: store.paths) else {
            return XCTFail("repair did not write valid settings")
        }
        XCTAssertNotEqual(repaired.accountInstanceUUID, settings.accountInstanceUUID)
        XCTAssertEqual(repaired.plugins, [:])
        try store.delete(account)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.accountDir(account).path))
    }

    // MARK: same-name rebuild and replay of an interrupted deletion

    func testSameNameRebuildRepairAndReplayKeepEachInstanceApart() throws {
        let store = try makeStore()
        let prior = try seed(account, in: store)
        let neighbour = try seed(other, in: store)
        let credentials = PluginSecrets(paths: store.paths)
        let neighbourCredential = try credentials.load(other, plugin: "hello-http")
        let held = store.paths.pluginSecretsDir.appendingPathComponent(account.rawValue, isDirectory: true)
        // The process dies after the commit, before the credential sweep: the deletion record stays.
        store.diskCheckpoint = { if $0 == "delete.hide" { _ = chmod(held.path, 0o755) } }
        XCTAssertThrowsError(try store.delete(account)) {
            guard case AccountStore.StoreError.deleteCleanup = $0 else { return XCTFail("delete did not commit") }
        }
        store.diskCheckpoint = { _ in }
        XCTAssertEqual(chmod(held.path, 0o700), 0)
        XCTAssertNotNil(try credentials.load(account, plugin: "hello-http"))

        // A new account with the same name, and its own extension, whose settings are then damaged.
        let current = try seed(account, in: store, plugin: "hello-two")
        XCTAssertNotEqual(current.accountInstanceUUID, prior.accountInstanceUUID)
        let currentCredential = try credentials.load(account, plugin: "hello-two")

        // Claiming the deleted instance is not proof: its credentials belong to the deletion.
        _ = try damage(account, in: store, claiming: prior.accountInstanceUUID)
        XCTAssertEqual(store.diagnosePluginSettings(account), .unprovable)
        let damaged = try damage(account, in: store, claiming: current.accountInstanceUUID)

        // Replay cannot tell the instances apart while the file is damaged, so it removes nothing.
        XCTAssertFalse(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
        XCTAssertEqual(try credentials.load(account, plugin: "hello-http")?.accountInstanceUUID, prior.accountInstanceUUID)
        XCTAssertTrue(try credentials.load(account, plugin: "hello-two") == currentCredential)
        XCTAssertEqual(try settingsBytes(account, in: store), damaged)

        guard case .repairable(let repair) = store.diagnosePluginSettings(account) else {
            return XCTFail("the old instance is accounted for by its deletion record")
        }
        XCTAssertEqual(repair.instance, current.accountInstanceUUID)
        try store.repairPluginSettings(repair)

        // Replay now removes only the deleted instance's credential.
        XCTAssertTrue(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
        XCTAssertNil(try credentials.load(account, plugin: "hello-http"))
        XCTAssertTrue(try credentials.load(account, plugin: "hello-two") == currentCredential)
        XCTAssertNotNil(try store.secrets.load(account))
        XCTAssertNoThrow(try store.load(account))

        try store.delete(account)
        XCTAssertNil(try credentials.load(account, plugin: "hello-two"))
        XCTAssertNil(try store.secrets.load(account))
        XCTAssertTrue(try credentials.load(other, plugin: "hello-http") == neighbourCredential)
        XCTAssertEqual(AccountPluginSettings.read(other, in: store.paths), .available(neighbour))
        XCTAssertNotNil(try store.secrets.load(other))
    }
}

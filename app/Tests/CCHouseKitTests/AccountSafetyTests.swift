import AppKit
import CCHCore
import CryptoKit
import Darwin
import XCTest
@testable import CCHouseKit

@MainActor
final class AccountSafetyTests: XCTestCase {
    private let id = AccountID("safety")!

    private func fixture(parent: String = "/tmp") throws -> AccountStore {
        let root = URL(fileURLWithPath: parent).appendingPathComponent("cch-safety-\(UUID().uuidString.prefix(8))")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: FileSecretStore(root: root))
        try store.prepareDirectories()
        return store
    }

    private func config(_ network: NetworkMode, version: String? = nil) -> AccountConfig {
        AccountConfig(id: id, displayName: "安全测试", macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 2048,
                      network: network,
                      proxy: network == .fixedNode ? .init(mode: "single", proto: "socks5", endpointLabel: "fixture", keychainRef: "fixture") : nil,
                      createdAt: Date(timeIntervalSince1970: 0), machineIdB64: "AAAA",
                      guestCapabilities: BaseManifest.required, baseVersion: version)
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func installBase(_ store: AccountStore, disk: String, efi: String, version: String) throws {
        let diskBytes = Data(disk.utf8), efiBytes = Data(efi.utf8)
        try diskBytes.write(to: store.paths.baseDisk)
        try efiBytes.write(to: store.paths.baseEFI)
        let manifest: [String: Any] = [
            "version": version, "capabilities": BaseManifest.required.map(\.rawValue),
            "disk": ["sha256": digest(diskBytes)], "efi": ["sha256": digest(efiBytes)],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: store.paths.baseManifest)
    }

    func testStaleConfigCannotOverwriteANewerSave() throws {
        let store = try fixture()
        try store.save(config(.offline))
        var stale = try store.load(id)
        var current = stale
        current.displayName = "更新的名称"
        try store.save(current)
        stale.clipboardSync.toggle()
        XCTAssertThrowsError(try store.save(stale))
        XCTAssertEqual(try store.load(id).displayName, current.displayName)
    }

    func testStoreReturnsTheExactPersistedConfigUsedByBindingRetry() throws {
        let store = try fixture()
        var proposed = config(.fixedNode)
        proposed.createdAt = Date(timeIntervalSince1970: 0.123)
        let committed = try store.save(proposed)
        XCTAssertEqual(committed, try store.load(id))
    }

    func testLegacyDeletePreservesVersionedCredentialWithUnprovenOwner() throws {
        let store = try fixture()
        try store.save(config(.fixedNode))
        let original = store.paths.accountDir(id)
        let hidden = store.paths.accountsDir.appendingPathComponent(".deleting-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: original, to: hidden)
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        try store.secrets.save(secret, for: id)
        XCTAssertFalse(store.recoverInterruptedUpgrades().cleanupFailures.isEmpty)
        XCTAssertEqual(try store.secrets.load(id), secret)
        XCTAssertTrue(FileManager.default.fileExists(atPath: hidden.path))
    }

    func testInvalidAccountWithoutJournalReservesIDAsBlocked() throws {
        let store = try fixture()
        try store.save(config(.offline))
        try Data("damaged".utf8).write(to: store.paths.configFile(id))
        XCTAssertEqual(store.state(of: id), .blocked(nil))
        XCTAssertTrue(store.takenAccountIDs.contains(id.rawValue))
        XCTAssertNil(store.reserve(.restart, for: id))
    }

    func testQuitLeavesDurableUpgradeForNextInstance() throws {
        let store = try fixture()
        try store.save(config(.offline, version: "13.20260101.1200"))
        try Data("original".utf8).write(to: store.paths.disk(id))
        try installBase(store, disk: "replacement", efi: "EFI", version: "13.20260102.1200")
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        let owner = try XCTUnwrap(rt.beginOperation(.upgrade))
        try model.store.beginUpgrade(id, confirmedTarget: try model.store.upgradeTarget(for: id), owner: owner)
        let before = try Data(contentsOf: store.paths.accountsDir.appendingPathComponent(".txn/safety/op.json"))
        model.stopAll {}
        XCTAssertThrowsError(try model.store.rollbackUpgrade(id))
        XCTAssertThrowsError(try model.store.commitUpgrade(id))
        XCTAssertEqual(try Data(contentsOf: store.paths.accountsDir.appendingPathComponent(".txn/safety/op.json")), before)
        XCTAssertEqual(try String(contentsOf: store.paths.disk(id), encoding: .utf8), "replacement")
    }

    func testDeletedIDCanBeRecreatedBeforeOldCredentialCleanup() throws {
        let store = try fixture()
        let files = FileSecretStore(root: store.paths.root)
        try installBase(store, disk: "base", efi: "EFI", version: "13.20260102.1200")
        try store.save(config(.fixedNode))
        let prior = ProxySecret(exit: "socks5://192.0.2.1:1080")
        try files.save(prior, for: id)
        let file = files.file(id)
        store.diskCheckpoint = { point in
            if point == "delete.hide" { XCTAssertEqual(chflags(file.path, UInt32(UF_IMMUTABLE)), 0) }
        }
        defer { _ = chflags(file.path, 0) }
        XCTAssertThrowsError(try store.delete(id)) { error in
            guard case AccountStore.StoreError.deleteCleanup = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(store.takenAccountIDs.contains(id.rawValue))
        XCTAssertEqual(chflags(file.path, 0), 0)
        store.diskCheckpoint = { _ in }
        let replacement = ProxySecret(exit: "socks5://198.51.100.2:1080")
        let node = try NodeURI.parse(replacement.exit).get()
        _ = try store.create(id: id, displayName: "重建", tier: .light, node: node, secret: replacement, probe: nil)
        XCTAssertTrue(store.recoverInterruptedUpgrades().cleanupFailures.isEmpty)
        XCTAssertEqual(try files.load(id), replacement)
        XCTAssertEqual(try store.load(id).displayName, "重建")
    }

    func testAppMigratesLayoutOnlyWithInstanceLockAndThenLeavesMarkerUntouched() throws {
        let store = try fixture()
        let marker = DataLayout.marker(in: store.paths.root)
        try Data("1\n".utf8).write(to: marker)
        let lockURL = store.paths.runDir.appendingPathComponent("app.lock")
        try withExtendedLifetime(InstanceLock.acquire(lockURL)) {
            XCTAssertThrowsError(try AppModel(paths: store.paths)) { XCTAssertTrue($0 is InstanceLock.Busy) }
            XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "1\n")
        }
        func launch() throws {
            let model = try AppModel(paths: store.paths)
            model.shutdownControl()
        }
        try launch()
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "2\n")
        var first = stat(), second = stat()
        XCTAssertEqual(lstat(marker.path, &first), 0)
        try launch()
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "2\n")
        XCTAssertEqual(lstat(marker.path, &second), 0)
        XCTAssertEqual(first.st_ino, second.st_ino)
        XCTAssertEqual(second.st_mode & 0o777, 0o600)
    }

    func testBindingPublishesTheUnifiedJournalBeforeStagingCredentials() throws {
        let store = try fixture()
        try store.save(config(.offline))
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        let journal = store.paths.accountsDir.appendingPathComponent(".txn/safety/op.json")
        XCTAssertThrowsError(try store.bindFixedNode(config(.fixedNode), secret: secret) {
            if $0 == .intentWritten {
                let bytes = try Data(contentsOf: journal)
                let record = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                XCTAssertEqual(record["version"] as? Int, 1)
                XCTAssertEqual(record["account_id"] as? String, self.id.rawValue)
                XCTAssertEqual(record["kind"] as? String, "bind")
                XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(secret.exit))
                throw RuntimeError("simulated cut")
            }
        }) { XCTAssertEqual(String(describing: $0), "simulated cut") }
        XCTAssertEqual(store.recoverInterruptedUpgrades().bindingRecovered, [id])
        XCTAssertEqual(try store.load(id).network, .offline)
    }

    func testUnreadableReadyBindingKeepsItsStagedSecretForRetry() throws {
        let store = try fixture()
        try store.save(config(.fixedNode))
        let old = ProxySecret(exit: "socks5://192.0.2.1:1080")
        let incoming = ProxySecret(exit: "socks5://198.51.100.2:1080")
        try store.secrets.save(old, for: id)
        var target = config(.fixedNode)
        target.displayName = "新节点"
        XCTAssertThrowsError(try store.bindFixedNode(target, secret: incoming) {
            if $0 == .readyWritten { throw RuntimeError("simulated cut") }
        })
        let directory = store.paths.accountDir(id)
        let staged = FileSecretStore(root: store.paths.root).directory.appendingPathComponent(".safety.replacement")
        XCTAssertEqual(chmod(directory.path, 0o600), 0)
        defer { chmod(directory.path, 0o700) }
        let first = store.recoverInterruptedUpgrades()
        XCTAssertEqual(first.bindingFailed.map { $0.0 }, [id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(try store.secrets.load(id), old)
        XCTAssertEqual(chmod(directory.path, 0o700), 0)
        XCTAssertEqual(store.recoverInterruptedUpgrades().bindingRecovered, [id])
        target.generation = 1
        XCTAssertEqual(try store.load(id), target)
        XCTAssertEqual(try store.secrets.load(id), incoming)
    }

    func testMissingStagedSecretCannotCommitOldCredentialAsReplacement() throws {
        let store = try fixture()
        let old = ProxySecret(exit: "socks5://192.0.2.1:1080")
        try store.save(config(.fixedNode))
        try store.secrets.save(old, for: id)
        var target = config(.fixedNode)
        target.displayName = "新节点"
        XCTAssertThrowsError(try store.bindFixedNode(target, secret: .init(exit: "socks5://198.51.100.2:1080")) {
            if $0 == .readyWritten { throw RuntimeError("simulated cut") }
        })
        try store.secrets.discardReplacement(id)
        XCTAssertEqual(store.recoverInterruptedUpgrades().bindingFailed.map { $0.0 }, [id])
        XCTAssertEqual(try store.secrets.load(id), old)
        XCTAssertEqual(try Data(contentsOf: store.paths.configFile(id)), try config(.fixedNode).encoded())
        XCTAssertThrowsError(try store.load(id))
    }

    func testCaseAliasOnDefaultAPFSKeepsAccountCredentialAndSignalsRename() throws {
        try checkCaseAlias(try fixture(), caseSensitive: false)
    }

    func testCaseAliasOnCaseSensitiveAPFSKeepsAccountCredentialAndSignalsRename() throws {
        try checkCaseAlias(try caseSensitiveFixture(), caseSensitive: true)
    }

    private func caseSensitiveFixture() throws -> AccountStore {
        let env = ProcessInfo.processInfo.environment
        let requirement = "Set CCH_CASE_SENSITIVE_ROOT to an isolated case-sensitive APFS mount"
        guard let mount = env["CCH_CASE_SENSITIVE_ROOT"], !mount.isEmpty else {
            if env["CI"] == "1" || env["CI"] == "true" { throw RuntimeError(requirement) }
            throw XCTSkip(requirement)
        }
        return try fixture(parent: mount)
    }

    private func checkCaseAlias(_ store: AccountStore, caseSensitive: Bool) throws {
        try store.save(config(.fixedNode))
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        let replacement = ProxySecret(exit: "socks5://198.51.100.2:1080")
        try store.secrets.save(secret, for: id)
        var target = config(.fixedNode)
        target.displayName = "换绑测试"
        XCTAssertThrowsError(try store.bindFixedNode(target, secret: replacement) {
            if $0 == .readyWritten { throw RuntimeError("simulated cut") }
        })
        let staged = FileSecretStore(root: store.paths.root).directory.appendingPathComponent(".safety.replacement")
        let fm = FileManager.default
        let canonical = store.paths.accountDir(id)
        let interim = canonical.deletingLastPathComponent().appendingPathComponent("interim")
        let alias = canonical.deletingLastPathComponent().appendingPathComponent("Safety")
        try fm.moveItem(at: canonical, to: interim)
        try fm.moveItem(at: interim, to: alias)
        XCTAssertEqual(fm.fileExists(atPath: canonical.path), !caseSensitive)
        func firstLaunch() throws {
            let model = try AppModel(paths: store.paths, secrets: FileSecretStore(root: store.paths.root))
            defer { model.shutdownControl() }
            XCTAssertTrue(model.runtimes.isEmpty)
            guard case .recoveryError(let message)? = model.dialog else { return XCTFail("Provide the Finder recovery dialog") }
            XCTAssertTrue(message.contains("改为 safety"))
        }
        try firstLaunch()
        XCTAssertTrue(try store.secrets.load(id) == secret, "Original credential must survive the first launch")
        XCTAssertTrue(fm.fileExists(atPath: staged.path), "Ready replacement must survive the first launch")
        XCTAssertTrue(store.takenAccountIDs.contains(id.rawValue))
        XCTAssertEqual(store.loadAllReporting().failures.map { $0.0 }, [id])
        try fm.moveItem(at: alias, to: interim)
        try fm.moveItem(at: interim, to: canonical)
        let relaunched = try AppModel(paths: store.paths, secrets: FileSecretStore(root: store.paths.root))
        defer { relaunched.shutdownControl() }
        target.generation = 1
        XCTAssertEqual(relaunched.runtimes.map(\.config), [target])
        XCTAssertTrue(try store.secrets.load(id) == replacement, "Second launch must finish the same transaction")
        XCTAssertFalse(fm.fileExists(atPath: staged.path))
    }

    func testCaseSensitiveAliasCleanupRequiresProofBeforeDeletingCredentials() throws {
        let store = try caseSensitiveFixture()
        let files = FileSecretStore(root: store.paths.root)
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        let fm = FileManager.default
        let canonical = store.paths.accountDir(id)
        let alias = store.paths.accountsDir.appendingPathComponent("Safety")
        let aliasConfig = alias.appendingPathComponent("config.json")
        let staged = files.directory.appendingPathComponent(".safety.replacement")
        try store.save(config(.fixedNode))
        try files.save(secret, for: id)
        try files.stageReplacement(secret, for: id, transaction: UUID())
        try fm.moveItem(at: canonical, to: alias)
        XCTAssertFalse(fm.fileExists(atPath: canonical.path))

        XCTAssertEqual(chmod(aliasConfig.path, 0), 0)
        defer { chmod(aliasConfig.path, 0o600) }
        XCTAssertTrue(store.recoverInterruptedUpgrades().cleanupFailures.isEmpty)
        XCTAssertTrue(try files.load(id) == secret)
        XCTAssertTrue(fm.fileExists(atPath: staged.path))
        XCTAssertTrue(store.takenAccountIDs.contains(id.rawValue))
        XCTAssertTrue(store.loadAllReporting().failures.first.map { "\($0.1)".contains("改为 safety") } == true)

        XCTAssertEqual(chmod(aliasConfig.path, 0o600), 0)
        XCTAssertTrue(store.recoverInterruptedUpgrades().cleanupFailures.isEmpty)
        XCTAssertTrue(try files.load(id) == secret)
        XCTAssertFalse(fm.fileExists(atPath: staged.path), "Verified owner has no replacement intent")

        var unrelated = config(.fixedNode)
        unrelated.id = try XCTUnwrap(AccountID("unrelated"))
        try FileOps.writeAtomically(unrelated.encoded(), to: aliasConfig, mode: 0o600)
        try files.stageReplacement(secret, for: id, transaction: UUID())
        XCTAssertTrue(store.recoverInterruptedUpgrades().cleanupFailures.isEmpty)
        XCTAssertNil(try files.load(id))
        XCTAssertFalse(fm.fileExists(atPath: staged.path))
        XCTAssertFalse(store.takenAccountIDs.contains(id.rawValue))
    }

    func testBaselinePreparationBeforeStatePublishedRecoversOriginalMedia() throws {
        let store = try fixture()
        let before = config(.offline, version: "13.20260101.1200")
        try store.save(before)
        let disk = Data("original vm disk".utf8), efi = Data("original vm efi".utf8)
        try disk.write(to: store.paths.disk(id))
        try efi.write(to: store.paths.efi(id))
        let journal = store.upgradeOld(id)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        try before.encoded().write(to: journal.appendingPathComponent("config.json"))
        try Data().write(to: journal.appendingPathComponent("retains-backups"))
        XCTAssertEqual(store.recoverInterruptedUpgrades().rolledBack, [id])
        XCTAssertEqual(try store.load(id), before)
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), disk)
        XCTAssertEqual(try Data(contentsOf: store.paths.efi(id)), efi)

        // The same disk and config identities do not make a recorded but unreadable phase safe.
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        try before.encoded().write(to: journal.appendingPathComponent("config.json"))
        try Data().write(to: journal.appendingPathComponent("retains-backups"))
        let state = journal.appendingPathComponent("state")
        try Data("swapping".utf8).write(to: state)
        XCTAssertEqual(chmod(state.path, 0), 0)
        defer { chmod(state.path, 0o600) }
        XCTAssertEqual(store.recoverInterruptedUpgrades().failed.map { $0.0 }, [id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertThrowsError(try store.load(id))
    }

    func testFailedIntentOnStoppedVMNeverReopensTheGate() throws {
        let store = try fixture()
        let original = config(.fixedNode)
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        let replacement = ProxySecret(exit: "socks5://198.51.100.2:1080")
        try store.save(original)
        try store.secrets.save(secret, for: id)
        let gate = NetGate()
        let previous = gate.open()
        let rt = AccountRuntime(config: try store.load(id), store: store, netGate: gate)
        let directory = store.paths.accountDir(id)
        let txn = store.paths.accountsDir.appendingPathComponent(".txn")
        try FileManager.default.createDirectory(at: txn, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        defer { chmod(directory.path, 0o700); chmod(txn.path, 0o700) }
        func failBeforeJournal() throws {
            XCTAssertThrowsError(try rt.applyNewNode(secret: replacement, node: try NodeURI.parse(replacement.exit).get(), probe: nil))
            XCTAssertFalse(store.bindingPending(id))
            XCTAssertFalse(gate.acceptsTraffic)
        }
        try failBeforeJournal()
        XCTAssertNil(rt.networkRetrySecret(userInitiated: false))

        XCTAssertEqual(chmod(directory.path, 0o600), 0)
        XCTAssertTrue(store.bindingPending(id), "An inaccessible intent is ambiguous")
        XCTAssertNil(rt.networkRetrySecret(userInitiated: true))
        XCTAssertEqual(chmod(directory.path, 0o700), 0)
        try store.secrets.save(replacement, for: id)
        XCTAssertNil(rt.networkRetrySecret(userInitiated: true))
        XCTAssertFalse(gate.acceptsTraffic)
        try store.secrets.save(secret, for: id)

        XCTAssertNil(rt.networkRetrySecret(userInitiated: true))
        XCTAssertFalse(gate.acceptsTraffic)
        XCTAssertThrowsError(try gate.arm(previous) { XCTFail("Revoked probe must not arm") })
    }

    func testOnlyTheStillRunningLockedVMCanReuseBindingRetryProof() {
        let vm = UUID()
        XCTAssertTrue(AccountRuntime.canResumeBindingVM(expected: vm, current: vm, running: true, fixedNodeLocked: true))
        XCTAssertFalse(AccountRuntime.canResumeBindingVM(expected: vm, current: nil, running: false, fixedNodeLocked: true))
        XCTAssertFalse(AccountRuntime.canResumeBindingVM(expected: vm, current: UUID(), running: true, fixedNodeLocked: true))
        XCTAssertFalse(AccountRuntime.canResumeBindingVM(expected: vm, current: vm, running: true, fixedNodeLocked: false))
    }

    func testHeldOldProbeCannotArmAfterReadyNodeSaveFailure() throws {
        let store = try fixture()
        try store.save(config(.fixedNode))
        try store.secrets.save(.init(exit: "socks5://192.0.2.1:1080"), for: id)
        let gate = NetGate()
        let old = gate.open()
        let rt = AccountRuntime(config: try store.load(id), store: store, netGate: gate)
        let configPath = store.paths.configFile(id).path
        var attemptedOldProxy = false
        let completeOldProbe = { try gate.arm(old) { attemptedOldProxy = true } }
        store.diskCheckpoint = { point in
            if point == "node.intent" { XCTAssertFalse(gate.acceptsTraffic, "must revoke before writing the intent") }
            if point == "node.promoted" { XCTAssertEqual(chflags(configPath, UInt32(UF_IMMUTABLE)), 0) }
        }
        defer { chflags(configPath, 0) }
        let replacement = ProxySecret(exit: "socks5://198.51.100.2:1080")
        XCTAssertThrowsError(try rt.applyNewNode(secret: replacement, node: try NodeURI.parse(replacement.exit).get(), probe: nil))
        XCTAssertTrue(store.bindingPending(id))
        XCTAssertEqual(try store.secrets.load(id), replacement, "failure injected after ready and promotion")
        XCTAssertNil(rt.networkRetrySecret(userInitiated: true))
        XCTAssertFalse(gate.acceptsTraffic)
        XCTAssertThrowsError(try completeOldProbe())
        XCTAssertFalse(attemptedOldProxy)
        XCTAssertEqual(chflags(configPath, 0), 0)
        store.diskCheckpoint = { _ in }
        XCTAssertEqual(store.recoverInterruptedUpgrades().bindingRecovered, [id])
        XCTAssertEqual(try store.secrets.load(id), replacement, "already-promoted UUID authenticates replay")
    }

    func testNodePromotionReplaysTransientConfigFailureInTheSameSession() throws {
        let store = try fixture()
        try store.save(config(.fixedNode))
        try store.secrets.save(.init(exit: "socks5://192.0.2.1:1080"), for: id)
        let rt = AccountRuntime(config: try store.load(id), store: store)
        let configPath = store.paths.configFile(id).path
        var promotions = 0
        store.diskCheckpoint = { point in
            guard point == "node.promoted" else { return }
            promotions += 1
            XCTAssertEqual(chflags(configPath, promotions == 1 ? UInt32(UF_IMMUTABLE) : 0), 0)
        }
        defer { _ = chflags(configPath, 0) }
        let replacement = ProxySecret(exit: "socks5://198.51.100.2:1080")
        try rt.applyNewNode(secret: replacement, node: try NodeURI.parse(replacement.exit).get(), probe: nil)
        XCTAssertEqual(promotions, 2)
        XCTAssertEqual(try store.secrets.load(id), replacement)
        XCTAssertEqual(try store.load(id), rt.config)
        XCTAssertEqual(rt.config.generation, 1)
        XCTAssertNil(rt.lifecycleRefusal)
    }

    func testDelayedIMEInputDoesNotSendDuringUpgrade() throws {
        let store = try fixture()
        try store.save(config(.offline))
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        _ = try XCTUnwrap(rt.beginOperation(.upgrade))
        model.imeVisible = true
        // Disconnected GuestChannel fails immediately and displays a toast if the input reaches it.
        model.sendIME("late input")
        XCTAssertTrue(model.imeVisible)
        XCTAssertNil(model.toast)
    }

    func testInterruptedFixedNodeBindingRecoversBeforeNormalLoad() throws {
        let store = try fixture()
        try store.save(config(.hostDirect))
        let original = try Data(contentsOf: store.paths.configFile(id))
        let target = try config(.fixedNode).encoded()
        let marker = store.paths.accountDir(id).appendingPathComponent(".fixed-node-binding.json")
        let intent: [String: Any] = ["original": original.base64EncodedString(), "target": target.base64EncodedString(), "ready": true]
        try JSONSerialization.data(withJSONObject: intent).write(to: marker)
        try store.secrets.save(ProxySecret(exit: "socks5://192.0.2.1:1080"), for: id)
        try Data("fixed_node\n".utf8).write(to: store.paths.fixedNodeLock(id))

        let relaunched = AccountStore(paths: store.paths, secrets: FileSecretStore(root: store.paths.root))
        _ = relaunched.recoverInterruptedUpgrades()
        XCTAssertEqual(try relaunched.load(id).network, .fixedNode)
        XCTAssertTrue(relaunched.isFixedNodeLocked(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testStoppedNATBindingRemovesMarkerAfterCommit() throws {
        let store = try fixture()
        try store.save(config(.hostDirect))
        let rt = AccountRuntime(config: try store.load(id), store: store)
        let marker = store.paths.accountDir(id).appendingPathComponent("nat-marker")
        let fm = FileManager.default
        try fm.createDirectory(at: marker, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        var bindingCommitted = false
        store.diskCheckpoint = { point in
            if point == "node.cleanup" {
                bindingCommitted = true
                XCTAssertTrue(fm.fileExists(atPath: marker.path), "Keep the marker through binding commit")
            }
        }
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        try rt.applyNewNode(secret: secret, node: try NodeURI.parse(secret.exit).get(), probe: nil)

        XCTAssertTrue(bindingCommitted)
        XCTAssertEqual(try store.load(id).network, .fixedNode)
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
    }

    func testStartupRemovesStaleNATMarkersOnlyForNonNATAccounts() throws {
        for network in [NetworkMode.fixedNode, .offline, .hostDirect] {
            let store = try fixture()
            try store.save(config(network))
            let marker = store.paths.accountDir(id).appendingPathComponent("nat-marker")
            let fm = FileManager.default
            try fm.createDirectory(at: marker, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])

            let model = try AppModel(paths: store.paths)
            defer { model.shutdownControl() }
            XCTAssertEqual(model.selected?.config.network, network)
            XCTAssertEqual(fm.fileExists(atPath: marker.path), network == .hostDirect, network.rawValue)
        }
    }

    func testNATMarkerCleanupFailureLeavesCommittedBindingUsableAndRetriesAtStartup() throws {
        let store = try fixture()
        try store.save(config(.hostDirect))
        let rt = AccountRuntime(config: try store.load(id), store: store)
        let fm = FileManager.default
        let marker = store.paths.accountDir(id).appendingPathComponent("nat-marker")
        try fm.createDirectory(at: marker, withIntermediateDirectories: false)
        let unexpectedFile = marker.appendingPathComponent("keep")
        let bytes = Data("unexpected contents".utf8)
        try bytes.write(to: unexpectedFile)

        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        try rt.applyNewNode(secret: secret, node: try NodeURI.parse(secret.exit).get(), probe: nil)
        XCTAssertEqual(rt.config.network, .fixedNode)
        XCTAssertFalse(store.bindingPending(id))
        XCTAssertEqual(try store.secrets.load(id), secret)
        XCTAssertEqual(try Data(contentsOf: unexpectedFile), bytes)

        XCTAssertTrue(store.recoverInterruptedUpgrades().cleanupFailures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: unexpectedFile), bytes)
        try fm.removeItem(at: unexpectedFile)
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        XCTAssertEqual(model.selected?.config.network, .fixedNode)
        XCTAssertNil(model.dialog)
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
    }

    func testBindingRecoversAtEachDurableCheckpoint() throws {
        enum ForcedExit: Error { case synthetic }
        for previous in [NetworkMode.hostDirect, .offline] {
            for checkpoint in AccountStore.BindingCheckpoint.allCases {
                let store = try fixture()
                try store.save(config(previous))
                let target = config(.fixedNode)
                let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
                XCTAssertThrowsError(try store.bindFixedNode(target, secret: secret) {
                    if $0 == checkpoint { throw ForcedExit.synthetic }
                })
                let relaunched = AccountStore(paths: store.paths, secrets: FileSecretStore(root: store.paths.root))
                XCTAssertThrowsError(try relaunched.load(id), "pending binding must never boot")
                XCTAssertEqual(relaunched.recoverInterruptedUpgrades().bindingRecovered, [id])
                let loaded = try relaunched.load(id)
                let rollsForward = checkpoint != .intentWritten && checkpoint != .secretWritten
                XCTAssertEqual(loaded.network, rollsForward ? .fixedNode : previous)
                XCTAssertEqual(relaunched.isFixedNodeLocked(id), rollsForward)
                XCTAssertEqual(try relaunched.secrets.load(id) != nil, rollsForward)
                XCTAssertFalse(relaunched.bindingPending(id))
                XCTAssertTrue(relaunched.recoverInterruptedUpgrades().bindingRecovered.isEmpty)
            }
        }
    }

    func testRestartThenResetInterleaveDoesNotRunAnotherStopCallback() throws {
        let store = try fixture()
        try store.save(config(.offline))
        let rt = AccountRuntime(config: try store.load(id), store: store)
        var waiting: (() -> Void)?
        var steps: [String] = []
        XCTAssertTrue(rt.runStoppedOperation(.restart, requestStop: { finished in
            waiting = finished
            steps.append("old VM stopping")
        }, onFailure: { XCTFail("\($0)") }) { _ in steps.append("restart VM starting") })
        let restart = try XCTUnwrap(rt.operation)
        XCTAssertFalse(rt.runStoppedOperation(.reset, requestStop: { _ in
            XCTFail("reset must not queue a second stop callback")
        }, onFailure: { XCTFail("\($0)") }) { _ in XCTFail("reset must not touch the disk") })
        XCTAssertNil(rt.beginOperation(.upgrade))
        XCTAssertNil(rt.beginOperation(.bind))
        let oldStop = try XCTUnwrap(waiting)
        oldStop()
        oldStop() // even a repeated acknowledgement can run the restart action only once
        XCTAssertEqual(steps, ["old VM stopping", "restart VM starting"])
        XCTAssertNil(rt.operation, "restarting hands off to ordinary start after stop acknowledgement")
        let oldVM = UUID(), newVM = UUID()
        XCTAssertFalse(AccountRuntime.acceptsReadyVM(oldVM, current: newVM, state: .running))
        XCTAssertFalse(AccountRuntime.acceptsReadyVM(newVM, current: newVM, state: .starting))
        XCTAssertTrue(AccountRuntime.acceptsReadyVM(newVM, current: newVM, state: .running))
        rt.finishOperation(restart)
        let reset = try XCTUnwrap(rt.beginOperation(.reset))
        oldStop()
        rt.finishOperation(restart)
        XCTAssertEqual(rt.operation, reset)
        XCTAssertEqual(steps, ["old VM stopping", "restart VM starting"])
    }

    func testUpgradeBlocksNewSharesAndRejectsAnExistingWriteSession() throws {
        let store = try fixture()
        try store.save(config(.offline))
        let rt = AccountRuntime(config: try store.load(id), store: store)
        rt.externalSessionOpened()
        let duringSession = rt.beginOperation(.upgrade)
        XCTAssertNil(duringSession, "An accepted CLI PTY or SSH request is already a writer")
        if let duringSession { rt.finishOperation(duringSession) }
        rt.externalSessionClosed()
        let permit = try XCTUnwrap(rt.beginOperation(.upgrade))
        XCTAssertThrowsError(try rt.setFolders([]), "A public share must not write while migration owns the VM")
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let selected = try XCTUnwrap(model.selected)
        let modelPermit = try XCTUnwrap(selected.beginOperation(.upgrade))
        model.setTab(.browser)
        XCTAssertEqual(model.tab, .overview)
        model.setTab(.terminal)
        XCTAssertEqual(model.tab, .overview)
        selected.finishOperation(modelPermit)
        rt.finishOperation(permit)
        XCTAssertNoThrow(try rt.setFolders([]))
    }

    func testShutdownClosesAdmissionForAlreadyStoppedAccounts() throws {
        let store = try fixture()
        try store.save(config(.offline))
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        var finished = false
        model.stopAll { finished = true }
        XCTAssertTrue(finished)
        XCTAssertNotNil(rt.lifecycleRefusal)
        XCTAssertNil(rt.beginOperation(.reset))
        model.setTab(.terminal)
        XCTAssertEqual(model.tab, .overview)
    }

    func testControlStartFailsWhenVZStartsButGuestNeverAnswers() async throws {
        _ = NSApplication.shared
        let store = try fixture()
        try store.save(config(.offline))
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let runtime = try XCTUnwrap(model.selected)
        defer { runtime.teardown(error: nil) }
        var completions: [Bool] = []
        let instance = runtime.beginStartAttempt(mode: .offline, bootLabel: nil) { result in
            switch result {
            case .success: completions.append(true)
            case .failure: completions.append(false)
            }
        }
        var deadline: (@MainActor () -> Void)?
        runtime.didStartMachine(for: instance, scheduleDeadline: { deadline = $0 }, connectGuest: {})
        XCTAssertEqual(runtime.startupStatusLabel, "正在启动…")
        XCTAssertNotNil(runtime.bootText)

        async let start = Self.control(.start(id), socket: store.paths.controlSocket.path)
        for _ in 0..<100 {
            if runtime.pendingStartCount == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(runtime.pendingStartCount, 2, "The real control request should wait for guestd")
        XCTAssertTrue(completions.isEmpty)
        let expire = try XCTUnwrap(deadline)
        expire()

        let reply = try await start
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(reply.code, "start_failed")
        let message = try XCTUnwrap(reply.error)
        XCTAssertEqual(message, "账号环境服务未响应。可关机后重新启动。")
        XCTAssertEqual(completions, [false])
        XCTAssertEqual(runtime.vmState, .running)
        XCTAssertNil(runtime.bootText)
        XCTAssertEqual(runtime.startupStatusLabel, "启动未确认")
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: true, error: nil, oauthPending: true,
                                           startupError: runtime.guestStartupError), .startupError(message))

        let repeated = try await Self.control(.start(id), socket: store.paths.controlSocket.path)
        XCTAssertFalse(repeated.ok)
        XCTAssertEqual(repeated.code, "start_failed")
        XCTAssertEqual(repeated.error, message)

        runtime.guest.onEvent?(.guiReady(width: 1280, height: 800))
        expire()
        let recovered = try await Self.control(.start(id), socket: store.paths.controlSocket.path)
        XCTAssertTrue(recovered.ok)
        XCTAssertEqual(recovered.state, .offline)
        XCTAssertEqual(completions, [false], "Late readiness must not complete the first start again")
        XCTAssertEqual(runtime.pendingStartCount, 0)
        XCTAssertTrue(runtime.guiReady)
        XCTAssertNil(runtime.startupStatusLabel)
        XCTAssertNil(runtime.guestStartupError)
    }

    func testFixedNodeRestartTimeoutReportsCommittedBinding() throws {
        _ = NSApplication.shared
        let store = try fixture()
        try store.save(config(.hostDirect))
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let runtime = try XCTUnwrap(model.selected)
        defer { runtime.teardown(error: nil) }
        let startingGeneration = runtime.config.generation
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        let node = try NodeURI.parse(secret.exit).get()
        let permit = try XCTUnwrap(runtime.beginOperation(.bind))
        var deadline: (@MainActor () -> Void)?
        runtime.finishFixedNodeBinding(secret: secret, node: node, probe: nil, permit: permit,
                                       restarted: { NodeWizard.reportNodeRestart($0, model: model) }) { completion in
            let instance = runtime.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: completion)
            runtime.didStartMachine(for: instance, timeout: .boundFixedNode,
                                    scheduleDeadline: { deadline = $0 }, connectGuest: {})
        }
        let committed = try model.store.load(id)
        XCTAssertEqual(committed.network, .fixedNode)
        XCTAssertGreaterThan(committed.generation, startingGeneration)
        XCTAssertEqual(runtime.config, committed)
        XCTAssertTrue(model.store.isFixedNodeLocked(id))
        XCTAssertFalse(model.store.bindingPending(id))
        XCTAssertNil(model.toast)

        try XCTUnwrap(deadline)()
        XCTAssertEqual(model.toast?.message, "已绑定固定节点，账号环境未响应")
        XCTAssertNil(model.dialog, "The committed binding must not produce a binding-failed dialog")
        XCTAssertTrue(runtime.guestStartupError?.hasPrefix("已绑定固定节点，账号环境未响应") == true)
        XCTAssertEqual(runtime.vmState, .running)
        XCTAssertEqual(runtime.phase, .pausedDisconnected)
        XCTAssertNil(runtime.operation)
        XCTAssertNil(runtime.lifecycleRefusal, "The existing account restart action is available")
        XCTAssertEqual(try model.store.load(id), committed, "Guest startup timeout must not rewrite a committed binding")
        XCTAssertThrowsError(try model.store.save(config(.hostDirect)), "The one-way lock survives startup failure")
    }

    func testFixedNodeFailureBeforeCommitReportsBindingFailure() throws {
        _ = NSApplication.shared
        let store = try fixture()
        try store.save(config(.hostDirect))
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let runtime = try XCTUnwrap(model.selected)
        defer { runtime.teardown(error: nil) }
        _ = runtime.beginStartAttempt(mode: .hostDirect, bootLabel: nil, completion: nil)
        let permit = try XCTUnwrap(runtime.beginOperation(.bind))
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        runtime.finishFixedNodeBinding(secret: secret, node: try NodeURI.parse(secret.exit).get(),
                                       probe: nil, permit: permit,
                                       restarted: { NodeWizard.reportNodeRestart($0, model: model) }) { _ in
            XCTFail("No new VM may start before binding commits")
        }
        guard case .error(let message)? = model.dialog else { return XCTFail("Expected binding failure") }
        XCTAssertTrue(message.hasPrefix("绑定固定节点失败："))
        XCTAssertNil(model.toast)
        XCTAssertEqual(try model.store.load(id).network, .hostDirect)
        XCTAssertFalse(model.store.isFixedNodeLocked(id))
        XCTAssertNil(runtime.operation)
    }

    func testControlStartAfterGuestPingDoesNotWaitForDesktop() async throws {
        _ = NSApplication.shared
        let store = try fixture()
        try store.save(config(.offline))
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let runtime = try XCTUnwrap(model.selected)
        defer { runtime.teardown(error: nil) }
        var completions = 0
        let instance = runtime.beginStartAttempt(mode: .offline, bootLabel: nil) { result in
            if case .failure(let error) = result { XCTFail("Guest ping failed startup: \(error)") }
            completions += 1
        }
        var deadline: (@MainActor () -> Void)?
        runtime.didStartMachine(for: instance, scheduleDeadline: { deadline = $0 }, connectGuest: {})
        runtime.confirmGuestStartup(for: instance, desktopReady: false)
        XCTAssertFalse(runtime.guiReady)
        XCTAssertNotNil(runtime.bootText, "The desktop overlay may still be in use")
        XCTAssertNil(runtime.startupStatusLabel)
        XCTAssertEqual(runtime.workspaceSidebarStatus, "已就绪 · 未联网")
        XCTAssertEqual(runtime.workspaceToolbarStatus, "已就绪 · 未联网")

        let reply = try await Self.control(.start(id), socket: store.paths.controlSocket.path)
        XCTAssertTrue(reply.ok)
        XCTAssertEqual(reply.state, .offline)
        try XCTUnwrap(deadline)()
        XCTAssertNil(runtime.bootText)
        XCTAssertFalse(runtime.guiReady)
        XCTAssertNil(runtime.guestStartupError)
        runtime.guest.onEvent?(.guiReady(width: 1280, height: 800))
        XCTAssertTrue(runtime.guiReady)
        XCTAssertEqual(completions, 1)

        // The current upgrade path checks that the guest control channel is connected.
        let permit = try XCTUnwrap(runtime.beginOperation(.upgrade))
        defer { runtime.finishOperation(permit) }
        var upgradeReplies = 0
        runtime.upgradeEnsureRunning { error in
            XCTAssertEqual(error?.localizedDescription, "账号环境服务尚未就绪")
            upgradeReplies += 1
        }
        XCTAssertEqual(upgradeReplies, 1)
    }

    func testGuestStartupIgnoresLateCallbacksFromStoppedInstance() throws {
        let store = try fixture()
        try store.save(config(.offline))
        let runtime = AccountRuntime(config: try store.load(id), store: store)
        var oldCompletions = 0
        let old = runtime.beginStartAttempt(mode: .offline, bootLabel: nil) { result in
            if case .success = result { XCTFail("Stopping an unconfirmed VM must fail its waiter") }
            oldCompletions += 1
        }
        var oldDeadline: (@MainActor () -> Void)?
        runtime.didStartMachine(for: old, scheduleDeadline: { oldDeadline = $0 }, connectGuest: {})
        let oldEvent = try XCTUnwrap(runtime.guest.onEvent)
        runtime.teardown(error: nil)
        let current = runtime.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        defer { runtime.teardown(error: nil) }
        runtime.didStartMachine(for: current, scheduleDeadline: { _ in }, connectGuest: {})

        try XCTUnwrap(oldDeadline)()
        oldEvent(.guiReady(width: 1280, height: 800))
        runtime.confirmGuestStartup(for: old, desktopReady: false)
        XCTAssertEqual(oldCompletions, 1)
        XCTAssertTrue(runtime.awaitingGuestStartup)
        XCTAssertFalse(runtime.guiReady)
        XCTAssertNil(runtime.guestStartupError)
        XCTAssertNotNil(runtime.bootText)
    }

    func testCLIStartReportsTimeoutAndLateRecovery() async throws {
        _ = NSApplication.shared
        guard let cli = ProcessInfo.processInfo.environment["CCH_TEST_START_CLI"] else {
            throw XCTSkip("Set CCH_TEST_START_CLI to the built cch executable")
        }
        let store = try fixture()
        try store.save(config(.offline))
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let runtime = try XCTUnwrap(model.selected)
        defer { runtime.teardown(error: nil) }
        let instance = runtime.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        var deadline: (@MainActor () -> Void)?
        runtime.didStartMachine(for: instance, scheduleDeadline: { deadline = $0 }, connectGuest: {})
        try XCTUnwrap(deadline)()
        let failed = try await runCLIStart(cli, root: store.paths.root)
        XCTAssertEqual(failed.status, 1)
        XCTAssertTrue(failed.output.isEmpty)
        XCTAssertEqual(failed.error, "cch: 账号环境服务未响应。可关机后重新启动。\n")

        runtime.confirmGuestStartup(for: instance, desktopReady: false)
        let recovered = try await runCLIStart(cli, root: store.paths.root)
        XCTAssertEqual(recovered.status, 0)
        XCTAssertEqual(recovered.output, "safety 已启动 · 未联网\n")
        XCTAssertTrue(recovered.error.isEmpty)
    }

    private func runCLIStart(_ executable: String, root: URL) async throws -> (status: Int32, output: String, error: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["start", id.rawValue]
        // Match only the isolated test server. On a missing socket the CLI must not launch an App.
        process.environment = ["CCHOUSE_HOME": root.path, "CCH_EXPECT_APP_PID": String(getpid())]
        let output = Pipe(), error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        for _ in 0..<200 {
            if !process.isRunning {
                return (process.terminationStatus,
                        String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                        String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw RuntimeError("cch start did not exit")
    }

    func testControlSocketRefusesPTYSSHAndAnApprovedShareDuringUpgrade() async throws {
        _ = NSApplication.shared
        let store = try fixture()
        try store.save(config(.offline, version: "13.20260101.1200"))
        try Data("old disk".utf8).write(to: store.paths.disk(id))
        try installBase(store, disk: "new disk", efi: "new EFI", version: "13.20260102.1200")
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        let project = store.paths.root.deletingLastPathComponent().appendingPathComponent("cch-project-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: project) }
        let folder = try FolderPolicy.inspect(project.path)
        let socket = store.paths.controlSocket.path
        let configBefore = try Data(contentsOf: store.paths.configFile(id))
        let ask = ControlRequest.attach(id, cols: 80, rows: 24, cwd: project.path, exec: [], share: .ask)
        let challenge = try await Self.control(ask, socket: socket)
        XCTAssertEqual(challenge.code, "folder_unshared")
        XCTAssertEqual(challenge.shareToken, AttachShare.token(folder.identity))

        let permit = try XCTUnwrap(rt.beginOperation(.upgrade))
        let attach = ControlRequest.attach(id, cols: 80, rows: 24, cwd: nil, exec: [], share: .skip)
        let share = ControlRequest.attach(id, cols: 80, rows: 24, cwd: project.path, exec: [], share: .allow(folder.identity))
        let requests = [ControlRequest.start(id), .sshProxy(id), attach, share]
        for phase in ["before swap", "swapped"] {
            if phase == "swapped" {
                rt.upgradeAdopt(try model.store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id), owner: permit))
                XCTAssertEqual(store.upgradeState(id), .swapped)
            }
            let configAtPhase = try Data(contentsOf: store.paths.configFile(id))
            for request in requests {
                let response = try await Self.control(request, socket: socket)
                XCTAssertFalse(response.ok)
                XCTAssertEqual(response.code, "busy", "\(phase): \(request.cmd)")
                XCTAssertEqual(response.error, "正在升级环境，请等待完成后再操作", "\(phase): \(request.cmd)")
            }
            XCTAssertEqual(try Data(contentsOf: store.paths.configFile(id)), configAtPhase)
            XCTAssertEqual(rt.vmState, .stopped)
        }
        rt.upgradeBlock("模拟升级回滚失败")
        rt.finishOperation(permit)
        for request in requests {
            let response = try await Self.control(request, socket: socket)
            XCTAssertEqual(response.code, "busy", request.cmd)
            XCTAssertEqual(response.error, "该账号升级回滚失败，已停用", request.cmd)
        }
        try store.rollbackUpgrade(id)
        var restored = try AccountConfig.decode(configBefore)
        restored.generation += 2
        XCTAssertEqual(try store.load(id), restored)
    }

    private nonisolated static func control(_ request: ControlRequest, socket path: String) async throws -> ControlResponse.Parsed {
        try await Task.detached {
            var address = try XCTUnwrap(ControlServer.address(path))
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw RuntimeError("fixture socket failed") }
            defer { close(fd) }
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { throw RuntimeError("fixture connect failed") }
            let requestLine = request.line()
            guard requestLine.withUnsafeBytes({ write(fd, $0.baseAddress!, $0.count) }) == requestLine.count else {
                throw RuntimeError("fixture write failed")
            }
            var reply = Data(), byte: UInt8 = 0
            while read(fd, &byte, 1) == 1, byte != 10 { reply.append(byte) }
            return try XCTUnwrap(ControlResponse.parse(reply))
        }.value
    }

    func testDeletionRejectedBeforeRenameKeepsConfigAndCredentials() throws {
        let store = try fixture()
        let before = try store.save(config(.fixedNode))
        let credential = ProxySecret(exit: "socks5://192.0.2.1:1080")
        try store.secrets.save(credential, for: id)
        let dir = store.paths.accountDir(id)
        XCTAssertEqual(chflags(dir.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(dir.path, 0) }
        XCTAssertThrowsError(try store.delete(id)) { error in
            if case AccountStore.StoreError.deleteCleanup = error { XCTFail("The account was not removed") }
        }
        XCTAssertEqual(try store.load(id), before)
        XCTAssertEqual(try store.secrets.load(id), credential)
        XCTAssertFalse(store.transactionPending(id))
    }

    func testSecretUnlinkFailureLeavesAHiddenDeletionForStartupToRetry() throws {
        let store = try fixture()
        let files = FileSecretStore(root: store.paths.root)
        try store.save(config(.fixedNode))
        try files.save(ProxySecret(exit: "socks5://192.0.2.1:1080"), for: id)
        let file = files.file(id)
        XCTAssertEqual(chflags(file.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(file.path, 0) }
        XCTAssertThrowsError(try store.delete(id)) {
            guard case AccountStore.StoreError.deleteCleanup = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(store.loadAll().isEmpty)
        XCTAssertNotNil(try files.load(id))
        XCTAssertFalse(store.recoverInterruptedUpgrades().cleanupFailures.isEmpty)
        XCTAssertEqual(chflags(file.path, 0), 0)
        XCTAssertTrue(store.recoverInterruptedUpgrades().cleanupFailures.isEmpty)
        XCTAssertNil(try files.load(id))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.accountsDir.path).isEmpty)
    }

    func testUpgradeBackupUnlinkFailurePreservesOwnershipForStartupReplay() throws {
        let store = try fixture()
        let paths = store.paths
        try store.save(config(.offline, version: "13.20260101.1200"))
        let original = Data("original".utf8)
        try original.write(to: paths.disk(id))
        try installBase(store, disk: "replacement", efi: "EFI", version: "13.20260102.1200")
        let target = try store.beginUpgrade(id, confirmedTarget: store.upgradeTarget(for: id))

        let journal = paths.accountsDir.appendingPathComponent(".txn/\(id.rawValue)/op.json")
        let operation = try JSONDecoder().decode(AccountTxn.Journal.self, from: Data(contentsOf: journal)).id.uuidString
        let recovery = paths.accountDir(id).appendingPathComponent("recovery", isDirectory: true)
        let backup = recovery.appendingPathComponent(operation, isDirectory: true)
        let hidden = recovery.appendingPathComponent(".cleanup-\(operation)", isDirectory: true)
        let oldDisk = backup.appendingPathComponent("disk.raw")
        let hiddenDisk = hidden.appendingPathComponent("disk.raw")
        let owner = try Data(contentsOf: backup.appendingPathComponent("owner.json"))
        let activeDisk = try Data(contentsOf: paths.disk(id))
        XCTAssertEqual(chflags(oldDisk.path, UInt32(UF_IMMUTABLE)), 0)
        defer {
            _ = chflags(oldDisk.path, 0)
            _ = chflags(hiddenDisk.path, 0)
        }

        XCTAssertThrowsError(try store.commitUpgrade(id))
        let cleanup = try Data(contentsOf: journal)
        XCTAssertEqual(try JSONDecoder().decode(AccountTxn.Journal.self, from: cleanup).phase, .cleanup)

        let blocked = AccountStore(paths: paths, secrets: FileSecretStore(root: paths.root))
        XCTAssertFalse(blocked.recoverInterruptedUpgrades().cleanupFailures.isEmpty)
        XCTAssertEqual(try? Data(contentsOf: hidden.appendingPathComponent("owner.json")), owner)
        XCTAssertEqual(blocked.recoveryLocation(for: id).path, hidden.path)
        XCTAssertEqual(try Data(contentsOf: hiddenDisk), original)
        XCTAssertEqual(try Data(contentsOf: journal), cleanup)
        XCTAssertEqual(try Data(contentsOf: paths.disk(id)), activeDisk)
        XCTAssertThrowsError(try blocked.load(id))

        XCTAssertEqual(chflags(hiddenDisk.path, 0), 0)
        let reopened = AccountStore(paths: paths, secrets: FileSecretStore(root: paths.root))
        XCTAssertTrue(reopened.recoverInterruptedUpgrades().cleanupFailures.isEmpty)
        XCTAssertFalse(reopened.transactionPending(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: hidden.path))
        XCTAssertEqual(try reopened.load(id), target)
        XCTAssertEqual(try Data(contentsOf: paths.disk(id)), activeDisk)
    }

    func testRecoverySweepsSecretScratchButProtectsAnUnloadableOwnersCredential() throws {
        let store = try fixture()
        let files = FileSecretStore(root: store.paths.root)
        let orphan = AccountID("orphan")!
        let credential = ProxySecret(exit: "socks5://192.0.2.1:1080")
        try files.save(credential, for: orphan)
        try files.stageReplacement(credential, for: orphan, transaction: UUID())
        try files.save(credential, for: id)
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: false)
        let scratch = [".orphan.json.123.456.tmp", "..orphan.replacement.123.456.tmp"]
        for name in scratch { try Data().write(to: files.directory.appendingPathComponent(name)) }
        let unknown = files.directory.appendingPathComponent(".manual-copy.tmp")
        try Data().write(to: unknown)
        XCTAssertTrue(store.recoverInterruptedUpgrades().cleanupFailures.isEmpty)
        XCTAssertEqual(try files.load(id), credential)
        XCTAssertNil(try files.load(orphan))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: files.directory.path)),
                       ["safety.json", unknown.lastPathComponent])
    }

    func testWizardSkipsAnAccountIDWhenItsDirectoryExistsButCannotLoad() throws {
        let store = try fixture()
        let blocked = AccountID("work")!
        try FileManager.default.createDirectory(at: store.paths.accountDir(blocked), withIntermediateDirectories: false)
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        XCTAssertTrue(model.runtimes.isEmpty)
        let wizard = NodeWizard(model: model, kind: .new, prefill: nil)
        wizard.name = "Work"
        XCTAssertEqual(wizard.accountID?.rawValue, "work-2")
    }

    func testStartChecksAnUpgradeJournalCreatedAfterRuntimeLoaded() throws {
        let store = try fixture()
        try store.save(config(.offline))
        let rt = AccountRuntime(config: try store.load(id), store: store)
        let journal = store.upgradeOld(id)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        try Data("swapped".utf8).write(to: journal.appendingPathComponent("state"))
        XCTAssertNotNil(rt.lifecycleRefusal)
        XCTAssertNil(rt.beginOperation(.restart))
        var error: Error?
        rt.start { result in if case .failure(let failure) = result { error = failure } }
        XCTAssertTrue(String(describing: error).contains("未完成的升级"))
        XCTAssertNil(rt.vm)
    }

    func testUnknownLegacyUpgradePhaseKeepsFilesAndPresentsFinderRecovery() throws {
        for phase in [nil, Data([0xff]), Data("unsupported".utf8)] {
            let store = try fixture()
            let old = config(.offline, version: "13.20260101.1200")
            let current = config(.offline, version: "13.20260201.1200")
            try store.save(current)
            try Data("possibly upgraded disk".utf8).write(to: store.paths.disk(id))
            try Data("possibly upgraded EFI".utf8).write(to: store.paths.efi(id))
            let journal = store.upgradeOld(id)
            let snapshot = journal.appendingPathComponent("config.json")
            try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
            try old.encoded().write(to: snapshot)
            if let phase { try phase.write(to: journal.appendingPathComponent("state")) }
            let model = try AppModel(paths: store.paths)
            defer { model.shutdownControl() }
            XCTAssertNil(model.selected)
            guard case .recoveryError? = model.dialog else { XCTFail("Provide the Finder recovery dialog"); continue }
            XCTAssertEqual(try Data(contentsOf: snapshot), try old.encoded())
            XCTAssertEqual(try AccountConfig.decode(Data(contentsOf: store.paths.configFile(id))), current)
            XCTAssertEqual(try String(contentsOf: store.paths.disk(id), encoding: .utf8), "possibly upgraded disk")
            XCTAssertEqual(try String(contentsOf: store.paths.efi(id), encoding: .utf8), "possibly upgraded EFI")
        }
    }

    func testChangedEFIWithSameDiskDoesNotUseTheApprovedTarget() throws {
        let store = try fixture()
        try store.save(config(.offline, version: "13.20260101.1200"))
        try Data("original account disk".utf8).write(to: store.paths.disk(id))
        try installBase(store, disk: "new disk", efi: "efi A", version: "13.20260102.1200")
        let approved = try store.upgradeTarget(for: id)
        for (efi, version) in [("efi B", "13.20260102.1200"), ("efi A", "13.20260103.1200")] {
            try installBase(store, disk: "new disk", efi: efi, version: version)
            XCTAssertThrowsError(try store.beginUpgrade(id, confirmedTarget: approved)) {
                guard case AccountStore.StoreError.upgradeTargetChanged = $0 else { return XCTFail("\($0)") }
            }
        }
        XCTAssertEqual(try String(contentsOf: store.paths.disk(id), encoding: .utf8), "original account disk")
        XCTAssertNil(store.upgradeState(id))
    }

    func testUpgradeDialogReusesTheTargetItShowedBeforeBackgroundInstall() throws {
        let store = try fixture()
        try store.save(config(.offline, version: "13.20260101.1200"))
        try Data("account disk".utf8).write(to: store.paths.disk(id))
        try installBase(store, disk: "base A", efi: "efi A", version: "13.20260102.1200")
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        model.presentUpgradeConfirmation(rt)
        guard case .upgrade(_, let displayed)? = model.dialog else { return XCTFail("missing confirmation target") }
        try installBase(store, disk: "base B", efi: "efi B", version: "13.20260103.1200")
        model.refreshBase()
        model.upgrade(rt, confirmedTarget: displayed)
        guard case .error(let message)? = model.dialog else { return XCTFail("obsolete confirmation should be refused") }
        XCTAssertTrue(message.contains("重新打开升级确认"))
        XCTAssertNil(rt.operation)
        XCTAssertEqual(try String(contentsOf: store.paths.disk(id), encoding: .utf8), "account disk")
    }

    func testLegacyRollbackWithoutEvidencePreservesFilesAndOffersRecovery() throws {
        let store = try fixture()
        let original = config(.offline, version: "13.20260101.1200")
        try store.save(original)
        try Data("unknown live disk".utf8).write(to: store.paths.disk(id))
        try Data("live EFI".utf8).write(to: store.paths.efi(id))
        try installBase(store, disk: "new disk", efi: "new EFI", version: "13.20260102.1200")
        let journal = store.upgradeOld(id)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        try original.encoded().write(to: journal.appendingPathComponent("config.json"))
        let marker = journal.appendingPathComponent("state")
        try Data("swapped\n".utf8).write(to: marker)
        // The current config predates the swapped mark: equality cannot show it was restored.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -20)],
                                             ofItemAtPath: store.paths.configFile(id).path)
        let before = try Data(contentsOf: store.paths.disk(id))
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        XCTAssertNil(model.selected)
        guard case .recoveryError(let message)? = model.dialog else { return XCTFail("missing recovery action") }
        XCTAssertTrue(message.contains("复制整个账号目录"))
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testLegacyRollbackWithDurableOldConfigOnlyNeedsCleanup() throws {
        let store = try fixture()
        let original = config(.offline, version: "13.20260101.1200")
        try store.save(original)
        try Data("restored writable account disk".utf8).write(to: store.paths.disk(id))
        try Data("restored EFI".utf8).write(to: store.paths.efi(id))
        try installBase(store, disk: "new disk", efi: "new EFI", version: "13.20260102.1200")

        let journal = store.upgradeOld(id)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        try original.encoded().write(to: journal.appendingPathComponent("config.json"))
        let marker = journal.appendingPathComponent("state")
        try Data("swapped\n".utf8).write(to: marker)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -20)], ofItemAtPath: marker.path)

        let before = try Data(contentsOf: store.paths.disk(id))
        let relaunched = AccountStore(paths: store.paths)
        XCTAssertEqual(relaunched.recoverInterruptedUpgrades().rolledBack, [id])
        XCTAssertEqual(try relaunched.load(id).baseVersion, original.baseVersion)
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), before)
        XCTAssertNil(relaunched.upgradeState(id))
    }
}

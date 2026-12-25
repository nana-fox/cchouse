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
                      baseVersion: version)
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func installBase(_ store: AccountStore, disk: String, efi: String, version: String) throws {
        let diskBytes = Data(disk.utf8), efiBytes = Data(efi.utf8)
        try diskBytes.write(to: store.paths.baseDisk)
        try efiBytes.write(to: store.paths.baseEFI)
        try BaseManifest(version: version, diskID: digest(Data(version.utf8)), diskSHA256: digest(diskBytes),
                         diskSize: UInt64(diskBytes.count), efiSHA256: digest(efiBytes)).encoded().write(to: store.paths.baseManifest)
    }

    func testStaleConfigCannotOverwriteANewerSave() throws {
        let store = try fixture()
        try store.save(config(.offline))
        var stale = try store.load(id)
        var current = stale
        current.displayName = "更新的名称"
        try store.save(current)
        stale.samePath.toggle()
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
        XCTAssertFalse(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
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
        _ = try store.create(id: id, displayName: "重建", node: node, secret: replacement, probe: nil)
        XCTAssertTrue(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
        XCTAssertEqual(try files.load(id), replacement)
        XCTAssertEqual(try store.load(id).displayName, "重建")
    }

    func testAppRefusesPreviousLayoutsBeforeWriting() throws {
        let store = try fixture()
        let marker = DataLayout.marker(in: store.paths.root)
        let names = try FileManager.default.contentsOfDirectory(atPath: store.paths.root.path).sorted()
        let lock = store.paths.runDir.appendingPathComponent("app.lock")
        for value in ["1", "2", ""] {
            let bytes = Data((value + "\n").utf8)
            try bytes.write(to: marker)
            XCTAssertThrowsError(try AppModel(paths: store.paths)) {
                guard case DataLayout.Refusal.unsupportedVersion = $0 else { return XCTFail("\($0)") }
            }
            XCTAssertEqual(try Data(contentsOf: marker), bytes)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.paths.root.path).sorted(), names)
            XCTAssertFalse(FileManager.default.fileExists(atPath: lock.path))
        }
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
        XCTAssertEqual(store.recoverInterruptedTransactions().bindingRecovered, [id])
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
        let first = store.recoverInterruptedTransactions()
        XCTAssertEqual(first.bindingFailed.map { $0.0 }, [id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(try store.secrets.load(id), old)
        XCTAssertEqual(chmod(directory.path, 0o700), 0)
        XCTAssertEqual(store.recoverInterruptedTransactions().bindingRecovered, [id])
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
        XCTAssertEqual(store.recoverInterruptedTransactions().bindingFailed.map { $0.0 }, [id])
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
        XCTAssertTrue(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
        XCTAssertTrue(try files.load(id) == secret)
        XCTAssertTrue(fm.fileExists(atPath: staged.path))
        XCTAssertTrue(store.takenAccountIDs.contains(id.rawValue))
        XCTAssertTrue(store.loadAllReporting().failures.first.map { "\($0.1)".contains("改为 safety") } == true)

        XCTAssertEqual(chmod(aliasConfig.path, 0o600), 0)
        XCTAssertTrue(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
        XCTAssertTrue(try files.load(id) == secret)
        XCTAssertFalse(fm.fileExists(atPath: staged.path), "Verified owner has no replacement intent")

        var unrelated = config(.fixedNode)
        unrelated.id = try XCTUnwrap(AccountID("unrelated"))
        try FileOps.writeAtomically(unrelated.encoded(), to: aliasConfig, mode: 0o600)
        try files.stageReplacement(secret, for: id, transaction: UUID())
        XCTAssertTrue(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
        XCTAssertNil(try files.load(id))
        XCTAssertFalse(fm.fileExists(atPath: staged.path))
        XCTAssertFalse(store.takenAccountIDs.contains(id.rawValue))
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
        XCTAssertEqual(store.state(of: id), .blocked(nil))
        XCTAssertNil(rt.networkRetrySecret(userInitiated: true))
        XCTAssertEqual(chmod(directory.path, 0o700), 0)
        try store.secrets.save(replacement, for: id)
        XCTAssertNil(rt.networkRetrySecret(userInitiated: true))
        XCTAssertFalse(gate.acceptsTraffic)
        try store.secrets.save(secret, for: id)

        XCTAssertNil(rt.networkRetrySecret(userInitiated: true))
        XCTAssertFalse(gate.acceptsTraffic)
        XCTAssertThrowsError(try gate.admit(previous))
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
        XCTAssertThrowsError(try gate.admit(old))
        XCTAssertEqual(chflags(configPath, 0), 0)
        store.diskCheckpoint = { _ in }
        XCTAssertEqual(store.recoverInterruptedTransactions().bindingRecovered, [id])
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

    func testStartupRefusesLegacyOperationsAndPreservesOriginals() throws {
        let store = try fixture()
        let paths = store.paths
        let files = FileSecretStore(root: paths.root)
        let fm = FileManager.default
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        let replacement = ProxySecret(exit: "socks5://198.51.100.2:1080")
        let healthy = AccountID("healthy")!
        var healthyConfig = config(.offline)
        healthyConfig.id = healthy
        try store.save(healthyConfig)

        let accountIDs = ["legacy-bind", "legacy-old", "legacy-new"].compactMap(AccountID.init)
        for account in accountIDs {
            var original = config(.fixedNode)
            original.id = account
            let directory = paths.accountDir(account)
            try store.save(original)
            try files.save(secret, for: account)
            let operation = UUID()
            try files.stageReplacement(replacement, for: account, transaction: operation)
            try Data("interrupted credential write".utf8).write(
                to: files.directory.appendingPathComponent(".\(account.rawValue).json.123.456.tmp"))
            try Data("live disk".utf8).write(to: paths.disk(account))
            try Data("live EFI".utf8).write(to: paths.efi(account))
            try fm.createDirectory(at: directory.appendingPathComponent("nat-marker"), withIntermediateDirectories: false)
            let backup = directory.appendingPathComponent("recovery/\(operation.uuidString)")
            try fm.createDirectory(at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let owner = AccountTxn.RecoveryOwner(account: account, operation: operation)
            try FileOps.writeAtomically(JSONEncoder().encode(owner), to: backup.appendingPathComponent("owner.json"), mode: 0o600)
            try Data("retained backup".utf8).write(to: backup.appendingPathComponent("disk.raw"))

            var target = original
            target.displayName = "旧操作的目标配置"
            switch account.rawValue {
            case "legacy-bind":
                let intent: [String: Any] = [
                    "original": try original.encoded().base64EncodedString(),
                    "target": try target.encoded().base64EncodedString(),
                    "replacementID": operation.uuidString, "ready": true
                ]
                try JSONSerialization.data(withJSONObject: intent).write(
                    to: directory.appendingPathComponent(".fixed-node-binding.json"))
            case "legacy-old", "legacy-new":
                let journal = directory.appendingPathComponent(account.rawValue == "legacy-old" ? ".reset-old" : ".reset-new")
                try fm.createDirectory(at: journal, withIntermediateDirectories: false)
                try Data("different disk".utf8).write(to: journal.appendingPathComponent("disk.raw"))
                try Data("different EFI".utf8).write(to: journal.appendingPathComponent("efi.nvram"))
                if account.rawValue == "legacy-new" {
                    try Data("installing".utf8).write(to: journal.appendingPathComponent("state"))
                    try target.encoded().write(to: paths.configFile(account))
                }
            default: XCTFail("Unexpected fixture account")
            }
        }

        func snapshot(_ directory: URL) throws -> [String: Data] {
            try Dictionary(uniqueKeysWithValues: fm.subpathsOfDirectory(atPath: directory.path).map { name in
                let entry = directory.appendingPathComponent(name)
                let isDirectory = try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                return (name, isDirectory ? Data() : try Data(contentsOf: entry))
            })
        }
        let directories = accountIDs.map(paths.accountDir) + [files.directory]
        let originals = try directories.map(snapshot)
        let diskHashes = try accountIDs.map { digest(try Data(contentsOf: paths.disk($0))) }
        let orphanScratch = files.directory.appendingPathComponent(".healthy.json.123.456.tmp")
        try Data().write(to: orphanScratch)

        let model = try AppModel(paths: paths, secrets: files)
        defer { model.shutdownControl() }
        let refusal = "环境目录含旧版（v0.1.7 及更早）未完成操作的残留，已拒绝加载并保留原件"
        XCTAssertEqual(model.runtimes.map(\.id), [healthy])
        XCTAssertEqual(model.store.state(of: healthy), .idle)
        if case .recoveryError(let message)? = model.dialog {
            for account in accountIDs { XCTAssertTrue(message.contains("\(account)：\(refusal)")) }
        } else {
            XCTFail("Startup must report the affected accounts and the reason for refusal")
        }
        for account in accountIDs {
            XCTAssertEqual(model.store.state(of: account), .blocked(nil), account.rawValue)
            XCTAssertThrowsError(try model.store.load(account, allowPendingReset: true)) {
                XCTAssertEqual(String(describing: $0), refusal)
            }
            XCTAssertNil(model.store.reserve(.delete, for: account))
        }
        for (directory, before) in zip(directories, originals) {
            XCTAssertTrue(try snapshot(directory) == before, directory.lastPathComponent)
        }
        XCTAssertEqual(try accountIDs.map { digest(try Data(contentsOf: paths.disk($0))) }, diskHashes)
        XCTAssertFalse(fm.fileExists(atPath: orphanScratch.path))
    }

    func testDanglingLegacyMarkerBlocksCurrentJournalReplay() throws {
        enum Interrupted: Error { case synthetic }
        let store = try fixture()
        try store.save(config(.offline))
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        XCTAssertThrowsError(try store.bindFixedNode(config(.fixedNode), secret: secret) {
            if $0 == .readyWritten { throw Interrupted.synthetic }
        })
        let fm = FileManager.default
        let marker = store.paths.accountDir(id).appendingPathComponent(".reset-new")
        try fm.createSymbolicLink(atPath: marker.path, withDestinationPath: "missing-reset-directory")
        let files = FileSecretStore(root: store.paths.root)
        let credential = files.directory.appendingPathComponent(".\(id.rawValue).replacement")
        let journal = store.paths.accountsDir.appendingPathComponent(".txn/\(id.rawValue)/op.json")
        let before = try [credential, journal, store.paths.configFile(id)].map { try Data(contentsOf: $0) }

        let recovery = store.recoverInterruptedTransactions()
        XCTAssertTrue(recovery.bindingRecovered.isEmpty)
        XCTAssertEqual(store.state(of: id), .blocked(nil))
        XCTAssertFalse(store.isFixedNodeLocked(id))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: marker.path), "missing-reset-directory")
        XCTAssertTrue(try [credential, journal, store.paths.configFile(id)].map { try Data(contentsOf: $0) } == before)
    }

    func testLegacyLookupWithNonDirectoryAccountRefusesLoad() throws {
        let store = try fixture()
        try Data().write(to: store.paths.accountDir(id))
        XCTAssertEqual(store.state(of: id), .blocked(nil))
        XCTAssertThrowsError(try store.load(id)) { error in
            guard case AccountStore.StoreError.legacyOperationPending = error else {
                return XCTFail("Expected legacy refusal for ENOTDIR")
            }
        }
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

        XCTAssertTrue(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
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
                XCTAssertEqual(relaunched.recoverInterruptedTransactions().bindingRecovered, [id])
                let loaded = try relaunched.load(id)
                let rollsForward = checkpoint != .intentWritten && checkpoint != .secretWritten
                XCTAssertEqual(loaded.network, rollsForward ? .fixedNode : previous)
                XCTAssertEqual(relaunched.isFixedNodeLocked(id), rollsForward)
                XCTAssertEqual(try relaunched.secrets.load(id) != nil, rollsForward)
                XCTAssertFalse(relaunched.bindingPending(id))
                XCTAssertTrue(relaunched.recoverInterruptedTransactions().bindingRecovered.isEmpty)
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
        XCTAssertNil(rt.beginOperation(.reset))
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

    func testPendingFixedNodeTabsShowTheBindPageWithoutStarting() throws {
        let store = try fixture()
        var pending = config(.fixedNode)
        pending.proxy = .pendingBinding(for: id)
        try store.save(pending)
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        for tab in [AppModel.Tab.browser, .terminal] {
            model.setTab(tab)
            XCTAssertEqual(model.tab, tab, "the workspace shows 待绑定节点 + 绑定节点")
            XCTAssertEqual(rt.vmState, .stopped)
            XCTAssertNil(rt.lastError, "no refused-start banner above the bind page")
        }
    }

    func testControlStartJoinsUpgradeWhileOtherActionsStayBlocked() async throws {
        _ = NSApplication.shared
        let store = try fixture()
        try installBase(store, disk: "source", efi: "efi", version: "13.20261204.1")
        _ = try store.create(id: id, displayName: "升级", network: .offline,
                             node: nil, secret: nil, probe: nil)
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: file))
        rt.upgradeManifest = { manifest }
        // The upgrade stays in progress until the test has sent every request that must meet it.
        let (upgrading, finishUpgrade) = AsyncStream<Void>.makeStream()
        defer { finishUpgrade.finish() }
        rt.prepareUpgradePackages = { _ in
            for await _ in upgrading {}
            throw ComponentDownloader.Failure.invalidCacheEntry
        }
        var failure: String?
        // A Desktop launch requires the upgrade. Ordinary boots can defer a cache failure.
        rt.start(bootPurpose: .desktopApp) { if case .failure(let error) = $0 { failure = String(describing: error) } }
        let socket = store.paths.controlSocket.path
        let stop = try await Self.control(.stop(id), socket: socket)
        XCTAssertEqual(stop.code, "busy")
        XCTAssertEqual(stop.error, "正在启动…")
        let session = AttachV2(cols: 80, rows: 24, tty: true, stdin: nil, cwd: .guestHome, exec: ["claude"])
        let account = id
        async let start = Self.control(.start(account), socket: socket)
        async let attach = Self.control(.attachV2(account, session), socket: socket)
        for _ in 0..<150 where rt.upgradeWaiters.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(rt.upgradeWaiters.count, 3, "both control requests join the upgrade already in progress")
        finishUpgrade.finish()
        for joined in try await [start, attach] {
            XCTAssertEqual(joined.code, "start_failed")
            XCTAssertEqual(joined.error, failure)
        }
        XCTAssertEqual(failure, "此环境无法自动更新，已保留原状。请重新启动环境。")
        XCTAssertEqual(rt.externalSessions, 0)
        XCTAssertFalse(store.transactionPending(id))
    }

    func testControlPowerRefusalsMatchTheCurrentAccount() async throws {
        _ = NSApplication.shared
        let store = try fixture()
        var pending = config(.fixedNode)
        pending.proxy = .pendingBinding(for: id)
        try store.save(pending)
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        let socket = store.paths.controlSocket.path
        let start = try await Self.control(.start(id), socket: socket)
        XCTAssertEqual(start.code, "start_failed")
        XCTAssertEqual(start.error, "需先绑定网络")
        let stopped = try await Self.control(.stop(id), socket: socket)
        XCTAssertEqual(stopped.state, .stopped)
        let edit = try XCTUnwrap(rt.beginPluginEdit("fixture"))
        defer { rt.finishPluginEdit(edit) }
        let denied = try await Self.control(.stop(id), socket: socket)
        XCTAssertEqual(denied.code, "busy")
        XCTAssertEqual(denied.error, AccountTxn.Kind.configurePlugin.status)
    }

    func testControlListKeepsPhaseAndReportsVMState() async throws {
        _ = NSApplication.shared
        let store = try fixture()
        try store.save(config(.offline))
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        defer { rt.teardown(error: nil) }
        func check(_ phase: AccountPhase, _ vmState: String) async throws {
            let response = try await Self.control(.list, socket: store.paths.controlSocket.path)
            let row = try XCTUnwrap(response.accounts.first)
            XCTAssertEqual(row.state, phase)
            XCTAssertEqual(row.lifecycle, vmState)
        }
        try await check(.stopped, "stopped")
        let instance = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        try await check(.stopped, "starting")
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        try await check(.offline, "running")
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

        // Swift 6.2 can misorder async-let teardown for indirect async results. Keep this
        // real control-socket request concurrent without stack-allocating a child result.
        let account = id
        let socket = store.paths.controlSocket.path
        let start = Task { try await Self.control(.start(account), socket: socket) }
        defer { start.cancel() }
        for _ in 0..<100 {
            if runtime.pendingStartCount == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(runtime.pendingStartCount, 2, "The real control request should wait for guestd")
        XCTAssertTrue(completions.isEmpty)
        let pluginList = try await Self.control(.pluginList, socket: socket)
        XCTAssertTrue(pluginList.ok)
        XCTAssertEqual(pluginList.plugins, [])
        let expire = try XCTUnwrap(deadline)
        expire()

        let reply = try await start.value
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(reply.code, "start_failed")
        let message = try XCTUnwrap(reply.error)
        XCTAssertEqual(message, "环境未响应，请重启后再试。")
        XCTAssertEqual(completions, [false])
        XCTAssertEqual(runtime.vmState, .running)
        XCTAssertNil(runtime.bootText)
        XCTAssertEqual(runtime.startupStatusLabel, "未响应")
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: true, error: nil, browserOpened: true,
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
                                       restarted: { NodeWizard.reportNodeRestart($0, replacing: false, model: model) }) { completion in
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
        XCTAssertNil(model.toast, "The persistent workspace banner carries the startup error")
        XCTAssertNil(model.dialog, "The committed binding must not produce a binding-failed dialog")
        XCTAssertTrue(runtime.guestStartupError?.hasPrefix("已绑定网络，环境未响应") == true)
        XCTAssertEqual(runtime.vmState, .running)
        XCTAssertEqual(runtime.phase, .pausedDisconnected)
        XCTAssertNil(runtime.operation)
        XCTAssertNil(runtime.lifecycleRefusal, "The existing account restart action is available")
        XCTAssertEqual(try model.store.load(id), committed, "Guest startup timeout must not rewrite a committed binding")
        XCTAssertThrowsError(try model.store.save(config(.hostDirect)), "The one-way lock survives startup failure")
    }

    /// Only a restart into the new network needs disk headroom, and only an admitted one may cut external sessions.
    func testBindingChecksSpaceBeforeRevokingExternalSessions() throws {
        let critical = HostDiskSpaceGuard.criticalBytes
        let cases: [(label: String, booted: NetworkMode?, free: UInt64?, error: String?, revoked: Int)] = [
            ("below the limit", .hostDirect, critical - 1, HostDiskSpaceGuard.maintenanceRefusal, 0),
            // The fixture has no VZ machine: this error is thrown right after the operation is admitted.
            ("at the limit", .hostDirect, critical, "未找到正在运行的环境", 1),
            ("unreadable", .hostDirect, nil, "未找到正在运行的环境", 1),
            ("live offline", .offline, critical - 1, nil, 0),
            ("live fixed node", .fixedNode, critical - 1, nil, 0),
            ("stopped", nil, critical - 1, nil, 1),
        ]
        for (label, booted, free, error, expected) in cases {
            let store = try fixture()
            let original = config(booted ?? .hostDirect)
            try store.save(original)
            if booted == .fixedNode { try store.secrets.save(.init(exit: "socks5://192.0.2.1:1080"), for: id) }
            store.availableBytes = { _ in free }
            let runtime = AccountRuntime(config: try store.load(id), store: store)
            defer { runtime.teardown(error: nil) }
            if let booted {
                let instance = runtime.beginStartAttempt(mode: booted, bootLabel: nil, completion: nil)
                runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
            }
            var revoked = 0
            runtime.onExternalSessionsRevoked = { revoked += 1 }
            let secret = ProxySecret(exit: "socks5://198.51.100.2:1080")
            var thrown: String?
            do {
                try runtime.applyNewNode(secret: secret, node: try NodeURI.parse(secret.exit).get(), probe: nil)
            } catch { thrown = String(describing: error) }
            XCTAssertEqual(thrown, error, label)
            XCTAssertEqual(revoked, expected, label)
            XCTAssertNil(runtime.operation, label)
            XCTAssertEqual(try store.load(id).network, error == nil ? .fixedNode : original.network, label)
            XCTAssertEqual(try store.secrets.load(id) == secret, error == nil, label)
        }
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
                                       restarted: { NodeWizard.reportNodeRestart($0, replacing: false, model: model) }) { _ in
            XCTFail("No new VM may start before binding commits")
        }
        guard case .error(let message)? = model.dialog else { return XCTFail("Expected binding failure") }
        XCTAssertTrue(message.hasPrefix("绑定网络失败："))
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
        XCTAssertEqual(runtime.workspaceSidebarStatus, "已就绪 · 离线")
        XCTAssertEqual(runtime.workspaceToolbarStatus, "已就绪 · 离线")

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
        XCTAssertEqual(failed.error, "cch: 环境未响应，请重启后再试。\n")

        runtime.confirmGuestStartup(for: instance, desktopReady: false)
        let recovered = try await runCLIStart(cli, root: store.paths.root)
        XCTAssertEqual(recovered.status, 0)
        XCTAssertEqual(recovered.output, "safety 已启动 · 离线\n")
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

    func testStaleReadOnlyScopeIsRecheckedOnBothTerminalRequests() async throws {
        let store = try fixture()
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = dir.appendingPathComponent("beta")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        var folder = FolderPolicy.makeFolder(try FolderPolicy.inspect(root.path), existing: [], readOnly: true)
        try fm.moveItem(at: root, to: dir.appendingPathComponent("old"))
        let child = root.appendingPathComponent("sub")
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        let sub = try FolderPolicy.inspect(child.path)
        let parent = try FolderPolicy.inspect(root.path)
        let ancestor = try FolderPolicy.inspect(dir.path)
        let unicode = ancestor.realPath + "/caf\u{e9}"
        try fm.createDirectory(atPath: unicode, withIntermediateDirectories: false)
        let alias = try FolderPolicy.inspect(unicode)
        let alternate = alias.realPath.utf8.elementsEqual(unicode.utf8) ? ancestor.realPath + "/cafe\u{301}" : unicode
        XCTAssertFalse(alias.realPath.utf8.elementsEqual(alternate.utf8))
        var cfg = config(.offline)
        cfg.sharedFolders = [folder]
        try store.save(cfg)
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        let socket = store.paths.controlSocket.path
        let before = try Data(contentsOf: store.paths.configFile(id))
        for strict in [false, true] {
            for samePath in [false, true] {
                rt.config.samePath = samePath
                for candidate in [sub, parent, ancestor, alias] {
                    if candidate == parent && pathconf(dir.path, _PC_CASE_SENSITIVE) == 1 { continue }
                    switch candidate {
                    case parent: folder.hostPath = (parent.realPath as NSString).deletingLastPathComponent + "/Beta"
                    case alias: folder.hostPath = alternate
                    default: folder.hostPath = parent.realPath
                    }
                    func request(_ share: AttachShare) -> ControlRequest {
                        if strict {
                            return .attachV2(id, AttachV2(cols: 80, rows: 24, tty: true, stdin: nil,
                                                          cwd: .host(candidate.realPath), exec: ["pwd"], share: share))
                        }
                        return .attach(id, cols: 80, rows: 24, cwd: candidate.realPath, exec: [], share: share)
                    }
                    folder.readOnly = false
                    rt.config.sharedFolders = [folder]
                    let prompt = try await Self.control(request(.ask), socket: socket)
                    XCTAssertEqual(prompt.code, "folder_unshared")
                    // `cch` words the attach_v2 question itself.
                    if !strict {
                        XCTAssertTrue(prompt.error?.contains("运行 \(id.cliAttachCommand) 确认共享") == true, "\(prompt)")
                    }
                    XCTAssertEqual(prompt.shareToken, AttachShare.token(candidate.identity))

                    // The earlier writable prompt (or an old CLI) supplies only the identity.
                    folder.readOnly = true
                    rt.config.sharedFolders = [folder]
                    for choice in [AttachShare.allow(candidate.identity), .ask] {
                        let denied = try await Self.control(request(choice), socket: socket)
                        XCTAssertFalse(denied.ok)
                        XCTAssertNil(denied.shareToken)
                        for text in ["只读", "已失效", "文件夹访问", "重新授权", "运行 \(id.cliAttachCommand) 重新确认"] {
                            XCTAssertTrue(denied.error?.contains(text) == true, "\(denied)")
                        }
                    }
                    XCTAssertEqual(rt.vmState, .stopped)
                    XCTAssertEqual(rt.config.sharedFolders, [folder])
                    XCTAssertEqual(try Data(contentsOf: store.paths.configFile(id)), before)
                }
            }
        }
    }

    func testTerminalApprovalCannotWidenOrGuessAcrossBothControlRequests() async throws {
        let store = try fixture()
        let fm = FileManager.default
        let project = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: project) }
        let snap = try FolderPolicy.inspect(project.path)
        var stale = FolderPolicy.makeFolder(snap, existing: [], readOnly: true, alias: "beta")
        stale.hostIno = 0
        var cfg = config(.offline)
        cfg.sharedFolders = [stale]
        try store.save(cfg)
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        let socket = store.paths.controlSocket.path
        let approved = AttachShare.allow(snap.identity, readOnly: true)
        var writable = stale
        writable.readOnly = false
        var duplicate = writable
        duplicate.id = "duplicate"
        duplicate.guestMount += "-2"

        for strict in [false, true] {
            func request(_ share: AttachShare, tty: Bool = true) -> ControlRequest {
                if strict {
                    return .attachV2(id, AttachV2(cols: 80, rows: 24, tty: tty, stdin: tty ? nil : .null,
                                                  cwd: .host(project.path), exec: ["pwd"], share: share))
                }
                return .attach(id, cols: 80, rows: 24, cwd: project.path, exec: [], share: share)
            }
            rt.config.sharedFolders = [stale]
            rt.folderIssues[stale.id] = "changed"
            let before = try Data(contentsOf: store.paths.configFile(id))
            let prompt = try await Self.control(request(.ask), socket: socket)
            XCTAssertEqual(prompt.code, "folder_unshared")
            XCTAssertEqual(prompt.shareReadOnly, true)
            XCTAssertEqual(prompt.shareToken, AttachShare.token(snap.identity))
            if strict {
                let pipe = try await Self.control(request(.ask, tty: false), socket: socket)
                XCTAssertEqual(pipe.code, "folder_unshared")
            }
            rt.folderIssues = [:]
            // Removed, made writable, or already remounted writable while the question was open.
            for records in [[], [writable], [FolderPolicy.makeFolder(snap, existing: [])]] {
                rt.config.sharedFolders = records
                let refusal = try await Self.control(request(approved), socket: socket)
                XCTAssertTrue(refusal.error?.contains("重新运行") == true)
                XCTAssertEqual(rt.config.sharedFolders, records)
            }
            rt.config.sharedFolders = [stale, duplicate]
            for choice in [AttachShare.ask, approved, .allow(snap.identity)] {
                let ambiguous = try await Self.control(request(choice), socket: socket)
                XCTAssertTrue(ambiguous.error?.contains("文件夹访问") == true)
                XCTAssertNil(ambiguous.shareToken)
            }
            XCTAssertEqual(rt.config.sharedFolders, [stale, duplicate])
            XCTAssertEqual(try Data(contentsOf: store.paths.configFile(id)), before)
            XCTAssertEqual(rt.vmState, .stopped)
        }
    }

    func testControlSocketRefusesPTYSSHAndAnApprovedShareDuringReset() async throws {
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

        let permit = try XCTUnwrap(rt.beginOperation(.reset))
        let attach = ControlRequest.attach(id, cols: 80, rows: 24, cwd: nil, exec: [], share: .skip)
        let share = ControlRequest.attach(id, cols: 80, rows: 24, cwd: project.path, exec: [], share: .allow(folder.identity))
        let requests = [ControlRequest.start(id), .sshProxy(id), attach, share]
        for phase in ["before reset", "after reset"] {
            if phase == "after reset" { try await rt.resetDisks(owner: permit) }
            let configAtPhase = try Data(contentsOf: store.paths.configFile(id))
            if phase == "before reset" { XCTAssertEqual(configAtPhase, configBefore) }
            for request in requests {
                let response = try await Self.control(request, socket: socket)
                XCTAssertFalse(response.ok)
                XCTAssertEqual(response.code, "busy", "\(phase): \(request.cmd)")
                XCTAssertEqual(response.error, "正在重置环境…", "\(phase): \(request.cmd)")
            }
            XCTAssertEqual(try Data(contentsOf: store.paths.configFile(id)), configAtPhase)
            XCTAssertEqual(rt.vmState, .stopped)
        }
        rt.finishOperation(permit)
        XCTAssertEqual(try store.load(id).baseVersion, "13.20260102.1200")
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
        XCTAssertFalse(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
        XCTAssertEqual(chflags(file.path, 0), 0)
        XCTAssertTrue(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
        XCTAssertNil(try files.load(id))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.accountsDir.path).isEmpty)
    }

    func testResetBackupUnlinkFailurePreservesOwnershipForStartupReplay() throws {
        let store = try fixture()
        let paths = store.paths
        try store.save(config(.offline, version: "13.20260101.1200"))
        let original = Data("original".utf8)
        try original.write(to: paths.disk(id))
        try installBase(store, disk: "replacement", efi: "EFI", version: "13.20260102.1200")
        enum Interrupted: Error { case beforeDisk }
        XCTAssertThrowsError(try store.reset(id) { checkpoint in
            if checkpoint == .afterConfig { throw Interrupted.beforeDisk }
        })
        let target = try AccountConfig.decode(Data(contentsOf: paths.configFile(id)))

        let journal = paths.accountsDir.appendingPathComponent(".txn/\(id.rawValue)/op.json")
        let operation = try JSONDecoder().decode(AccountTxn.Journal.self, from: Data(contentsOf: journal)).id.uuidString
        let recovery = paths.accountDir(id).appendingPathComponent("recovery", isDirectory: true)
        let backup = recovery.appendingPathComponent(operation, isDirectory: true)
        let hidden = recovery.appendingPathComponent(".cleanup-\(operation)", isDirectory: true)
        let oldDisk = backup.appendingPathComponent("old-disk.raw")
        let hiddenDisk = hidden.appendingPathComponent("old-disk.raw")
        let owner = try Data(contentsOf: backup.appendingPathComponent("owner.json"))
        let activeDisk = Data("replacement".utf8)
        XCTAssertEqual(chflags(oldDisk.path, UInt32(UF_IMMUTABLE)), 0)
        defer {
            _ = chflags(oldDisk.path, 0)
            _ = chflags(hiddenDisk.path, 0)
        }

        XCTAssertFalse(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
        let cleanup = try Data(contentsOf: journal)
        XCTAssertEqual(try JSONDecoder().decode(AccountTxn.Journal.self, from: cleanup).phase, .cleanup)

        let blocked = AccountStore(paths: paths, secrets: FileSecretStore(root: paths.root))
        XCTAssertFalse(blocked.recoverInterruptedTransactions().cleanupFailures.isEmpty)
        XCTAssertEqual(try? Data(contentsOf: hidden.appendingPathComponent("owner.json")), owner)
        XCTAssertEqual(blocked.recoveryLocation(for: id).path, hidden.path)
        XCTAssertEqual(try Data(contentsOf: hiddenDisk), original)
        XCTAssertEqual(try Data(contentsOf: journal), cleanup)
        XCTAssertEqual(try Data(contentsOf: paths.disk(id)), activeDisk)
        XCTAssertThrowsError(try blocked.load(id))

        XCTAssertEqual(chflags(hiddenDisk.path, 0), 0)
        let reopened = AccountStore(paths: paths, secrets: FileSecretStore(root: paths.root))
        XCTAssertTrue(reopened.recoverInterruptedTransactions().cleanupFailures.isEmpty)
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
        XCTAssertTrue(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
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

    func testStartupRecoveryClassificationDoesNotDependOnChinesePrefix() throws {
        // Explicit entry partitioning must honor entry.kind, never Chinese string prefixes.
        let partitioned = AppModel.partitionStartupRecoveryEntries([
            .init(kind: .blocking, message: "以下环境的网络绑定恢复失败，暂不加载：\nwork：boom"),
            .init(kind: .informational, message: "以下账号的重置已自动恢复：work"),
            .init(kind: .blocking, message: "自定义阻塞提示"),
            .init(kind: .informational, message: "已处理上次中断的网络绑定：personal"),
        ])
        XCTAssertEqual(partitioned.blocking, [
            "以下环境的网络绑定恢复失败，暂不加载：\nwork：boom",
            "自定义阻塞提示",
        ])
        XCTAssertEqual(partitioned.informational, [
            "以下账号的重置已自动恢复：work",
            "已处理上次中断的网络绑定：personal",
        ])

        // Full summarizeStartupRecovery maps every AccountStore.Recovery & LoadedAccounts bucket accurately.
        let a = try XCTUnwrap(AccountID("work"))
        let b = try XCTUnwrap(AccountID("personal"))
        let c = try XCTUnwrap(AccountID("side"))
        let d = try XCTUnwrap(AccountID("broken"))
        let err = AccountStore.StoreError.bindingPending(b)
        let summary = AppModel.summarizeStartupRecovery(
            recovery: .init(
                bindingRecovered: [a],
                bindingFailed: [(b, err)],
                resetRecovered: [c],
                resetFailed: [(c, err)],
                failed: [(d, err)],
                cleanupFailures: [err]
            ),
            loaded: .init(configs: [], failures: [(d, err)], enumerationError: err),
            hadCorruptedState: true
        )
        XCTAssertEqual(summary.informational.count, 3)
        XCTAssertEqual(summary.blocking.count, 6)
        XCTAssertTrue(summary.isRecoveryError)
        XCTAssertEqual(summary.recoveryAccountIDs, [b, c, d])

        // Enumeration error alone is blocking (.error), not .recoveryError.
        let enumOnly = AppModel.summarizeStartupRecovery(
            recovery: .init(),
            loaded: .init(configs: [], failures: [], enumerationError: err),
            hadCorruptedState: false
        )
        XCTAssertEqual(enumOnly.blocking.count, 1)
        XCTAssertTrue(enumOnly.informational.isEmpty)
        XCTAssertFalse(enumOnly.isRecoveryError)
        XCTAssertTrue(enumOnly.recoveryAccountIDs.isEmpty)
    }

}

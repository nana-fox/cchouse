import CCHCore
import CryptoKit
import Darwin
import XCTest
@testable import CCHouseKit

/// Runs the production store in two fresh XCTest processes at each durable cut.
final class AccountCrashTests: XCTestCase {
    private enum Operation: String, CaseIterable {
        case create, createOffline, delete, deleteOffline, replace, reset
        case upgrade, rollback, bind, bindOffline, upgradeWithoutEFI, rollbackWithoutEFI
    }

    private func expectedBoundaries(_ operation: Operation) -> Set<String> {
        switch operation {
        case .create, .createOffline: return ["create.directory", "create.config", "create.publish"]
        case .delete, .deleteOffline: return ["delete.hide", "delete.secret", "delete.directory"]
        case .replace: return ["node.intent", "node.secret", "node.ready", "node.promoted", "node.config", "node.cleanup"]
        case .bind, .bindOffline: return ["node.intent", "node.secret", "node.ready", "node.lock", "node.config", "node.cleanup"]
        case .reset: return ["reset.backupDisk", "reset.prepared", "reset.config", "reset.installing", "reset.installDisk", "reset.installEFI"]
        case .upgrade, .upgradeWithoutEFI:
            return ["upgrade.publish", "upgrade.moveDisk", "upgrade.config", "upgrade.swapped", "upgrade.committing"]
        case .rollback, .rollbackWithoutEFI:
            return ["upgrade.rollbackDisk", "upgrade.rollbackConfig", "journal.retired", "journal.cleaned"]
        }
    }

    private let id = AccountID("crash-account")!

    func testEveryAccountDiskCheckpointSurvivesProcessDeath() throws {
        for operation in Operation.allCases {
            try withRoot { root in
                try seed(root, for: operation)
                XCTAssertEqual(try child(root, operation, mode: "operate").terminationStatus, 0)
                let steps = try checkpoints(in: root, mode: "operate")
                XCTAssertTrue(expectedBoundaries(operation).isSubset(of: steps), operation.rawValue)
                var recoveryCuts = 0
                for (index, step) in steps.enumerated() {
                    let point = step == "upgrade.cleanupStaging" && steps.prefix(index).contains("upgrade.committing")
                        ? "upgrade.committedCleanup" : step
                    try withRoot { cut in
                        try seed(cut, for: operation)
                        let crashed = try child(cut, operation, mode: "operate", step: index + 1)
                        assertKill(crashed, "\(operation.rawValue) / \(point)")
                        let recoverySteps = try withCopy(of: cut) { copy in
                            try assertRecovery(copy, operation, point: point)
                            return try checkpoints(in: copy, mode: "recover")
                        }
                        // Start each replay from the same first crash state. Kill recovery itself,
                        // then recover from that cut in another fresh process, with identical expectations.
                        for (retryIndex, recoveryPoint) in recoverySteps.enumerated() {
                            try withCopy(of: cut) { copy in
                                let replay = try child(copy, operation, mode: "recover", step: retryIndex + 1, point: point)
                                assertKill(replay, "\(operation.rawValue) / \(point) / \(recoveryPoint)")
                                try assertRecovery(copy, operation, point: point)
                            }
                        }
                        recoveryCuts += recoverySteps.count
                    }
                }
                print("Crash coverage \(operation.rawValue): \(steps.count) operation cuts, \(recoveryCuts) recovery cuts")
            }
        }
    }

    private func assertKill(_ process: Process, _ context: String) {
        XCTAssertEqual(process.terminationReason, .uncaughtSignal, context)
        XCTAssertEqual(process.terminationStatus, SIGKILL, context)
    }

    private func assertRecovery(_ root: URL, _ operation: Operation, point: String) throws {
        let recovered = try child(root, operation, mode: "recover", point: point)
        if recovered.terminationStatus != 0 {
            let log = try String(contentsOf: root.appendingPathComponent("recover.log"), encoding: .utf8)
            XCTFail("\(operation.rawValue) / \(point): \(log)")
        }
    }

    private func checkpoints(in root: URL, mode: String) throws -> [String] {
        try String(contentsOf: root.appendingPathComponent(mode == "operate" ? "checkpoints" : "recovery-checkpoints"),
                   encoding: .utf8).split(separator: "\n").map(String.init)
    }

    private func withCopy<T>(of original: URL, _ body: (URL) throws -> T) throws -> T {
        let copy = original.deletingLastPathComponent().appendingPathComponent("cchouse-replay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.copyItem(at: original, to: copy)
        return try body(copy)
    }

    func testRecoveryAtSwappedPublishesItsOwnCheckpoints() throws {
        try withRoot { root in
            try seed(root, for: .rollback)
            XCTAssertEqual(try child(root, .upgrade, mode: "recover", point: "upgrade.swapped").terminationStatus, 0)
            let steps = try String(contentsOf: root.appendingPathComponent("recovery-checkpoints"), encoding: .utf8)
            XCTAssertTrue(steps.contains("upgrade.rollbackDisk"))
        }
    }

    func testRecoveryOracleRejectsMatchingWrongGenerationAndMissingLock() throws {
        try withRoot { root in
            try seed(root, for: .rollback)
            try makeStore(root).commitUpgrade(id)
            let falselyCommitted = try child(root, .upgrade, mode: "recover", point: "upgrade.swapped")
            XCTAssertNotEqual(falselyCommitted.terminationStatus, 0,
                              "Matching new media and config cannot satisfy an uncommitted phase")
        }
        try withRoot { root in
            try seed(root, for: .replace)
            try FileManager.default.removeItem(at: makeStore(root).paths.fixedNodeLock(id))
            let missingLock = try child(root, .replace, mode: "recover", point: "node.intent")
            XCTAssertNotEqual(missingLock.terminationStatus, 0,
                              "A normal load must not silently heal a missing fixed-node lock on behalf of validation")
        }
    }

    /// The normal test runner calls this without worker arguments.
    func testCrashWorker() throws {
        let env = ProcessInfo.processInfo.environment
        guard let mode = env["CCH_CRASH_WORKER"] else { return }
        let root = URL(fileURLWithPath: try XCTUnwrap(env["CCHOUSE_HOME"]), isDirectory: true)
        let operation = try XCTUnwrap(env["CCH_CRASH_OPERATION"].flatMap(Operation.init(rawValue:)))
        let store = makeStore(root)
        let killAt = env["CCH_CRASH_STEP"].flatMap(Int.init)
        var steps: [String] = []
        store.diskCheckpoint = { point in
            steps.append(point)
            if steps.count == killAt { kill(getpid(), SIGKILL) }
        }
        if mode == "recover" {
            let point = try XCTUnwrap(env["CCH_CRASH_POINT"])
            let expected = try expectedState(store, operation: operation, point: point)
            try recover(store, expected: expected)
            let firstReplay = steps
            try recover(makeStore(root), expected: expected)
            try firstReplay.joined(separator: "\n").write(
                to: root.appendingPathComponent("recovery-checkpoints"), atomically: true, encoding: .utf8)
            return
        }

        let secret = credential(replacement: true)
        switch operation {
        case .create: try create(store, mode: .fixedNode)
        case .createOffline: try create(store, mode: .offline)
        case .delete, .deleteOffline: try store.delete(id)
        case .replace, .bind, .bindOffline:
            var config = try store.load(id)
            config.network = .fixedNode
            config.proxy = AccountStore.proxyBlock(id: id, node: try NodeURI.parse(secret.exit).get(), secret: secret)
            try store.bindFixedNode(config, secret: secret)
        case .reset: try store.reset(id)
        case .upgrade, .upgradeWithoutEFI:
            try store.prepareUpgradeStaging(id)
            try store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id))
            try store.commitUpgrade(id)
        case .rollback, .rollbackWithoutEFI: try store.rollbackUpgrade(id)
        }
        try steps.joined(separator: "\n").write(to: root.appendingPathComponent("checkpoints"), atomically: true, encoding: .utf8)
    }

    private func child(_ root: URL, _ operation: Operation, mode: String, step: Int? = nil, point: String? = nil) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["xctest", "-XCTest", "CCHouseKitTests.AccountCrashTests/testCrashWorker", Bundle(for: Self.self).bundleURL.path]
        var env = ProcessInfo.processInfo.environment
        env["CCHOUSE_HOME"] = root.path
        env["CCH_CRASH_WORKER"] = mode
        env["CCH_CRASH_OPERATION"] = operation.rawValue
        env["CCH_CRASH_STEP"] = step.map(String.init)
        env["CCH_CRASH_POINT"] = point
        process.environment = env
        let log = root.appendingPathComponent(mode + ".log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        if step == nil, mode == "operate", process.terminationStatus != 0 {
            XCTFail(try String(contentsOf: log, encoding: .utf8))
        }
        return process
    }

    private func withRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cchouse-crash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func makeStore(_ root: URL) -> AccountStore {
        AccountStore(paths: CCHPaths(root: root), secrets: FileSecretStore(root: root))
    }

    private func seed(_ root: URL, for operation: Operation) throws {
        let store = makeStore(root)
        try store.prepareDirectories()
        try installMedia(store, version: "13.20261001.1200")
        switch operation {
        case .create, .createOffline: return
        case .bind: try create(store, mode: .hostDirect)
        case .bindOffline, .deleteOffline: try create(store, mode: .offline)
        default: try create(store, mode: .fixedNode)
        }
        try Data(contentsOf: store.paths.configFile(id)).write(to: root.appendingPathComponent("fixture-original.json"))
        try installMedia(store, version: "13.20261130.0800")
        if operation == .upgradeWithoutEFI || operation == .rollbackWithoutEFI {
            try FileManager.default.removeItem(at: store.paths.efi(id))
        }
        let fm = FileManager.default
        if operation == .bind || operation == .bindOffline {
            let marker = store.paths.accountDir(id).appendingPathComponent("nat-marker")
            try fm.createDirectory(at: marker, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        }
        if operation == .upgrade {
            try store.prepareUpgradeStaging(id) // exercise discarding an earlier backup workspace
        }
        if operation == .reset {
            try fm.createDirectory(at: store.resetJournal(id).appendingPathExtension("retired"), withIntermediateDirectories: false)
        }
        if operation == .upgrade || operation == .rollback {
            try fm.createDirectory(at: store.upgradeOld(id).appendingPathExtension("retired"), withIntermediateDirectories: false)
        }
        if operation == .rollback || operation == .rollbackWithoutEFI {
            try store.prepareUpgradeStaging(id)
            try store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id))
            try Data().write(to: store.upgradeOld(id).appendingPathComponent("replacement.tmp"))
        }
    }

    private func installMedia(_ store: AccountStore, version: String) throws {
        let disk = Data(("disk-" + version).utf8)
        let efi = Data(("efi-" + version).utf8)
        try disk.write(to: store.paths.baseDisk)
        try efi.write(to: store.paths.baseEFI)
        try JSONSerialization.data(withJSONObject: [
            "version": version,
            "capabilities": BaseManifest.required.map(\.rawValue),
            "disk": ["sha256": digest(disk)],
            "efi": ["sha256": digest(efi)]
        ]).write(to: store.paths.baseManifest)
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func credential(replacement: Bool = false) -> ProxySecret {
        ProxySecret(exit: replacement ? "socks5://198.51.100.2:1080" : "socks5://192.0.2.1:1080")
    }

    private func create(_ store: AccountStore, mode: NetworkMode) throws {
        let secret = credential()
        let node = try NodeURI.parse(secret.exit).get()
        _ = try store.create(id: id, displayName: "Crash", tier: .light, network: mode,
                             node: mode == .fixedNode ? node : nil, secret: mode == .fixedNode ? secret : nil, probe: nil)
    }

    private struct ExpectedState {
        let present: Bool
        let config: AccountConfig?
        let version: String
        let network: NetworkMode
        let secret: ProxySecret?
        let hasEFI: Bool
        let mustAlreadyBeLocked: Bool
    }

    private func expectedState(_ store: AccountStore, operation: Operation, point: String) throws -> ExpectedState {
        let oldVersion = "13.20261001.1200"
        let newVersion = "13.20261130.0800"
        switch operation {
        case .create, .createOffline, .delete, .deleteOffline:
            let offline = operation == .createOffline || operation == .deleteOffline
            return ExpectedState(present: point == "create.publish", config: nil, version: oldVersion,
                                 network: offline ? .offline : .fixedNode,
                                 secret: offline ? nil : credential(), hasEFI: true,
                                 mustAlreadyBeLocked: operation == .create && point == "create.publish")
        default: break
        }

        // All established accounts come from a snapshot captured before performing the operation.
        var before = try AccountConfig.decode(Data(contentsOf: store.paths.root.appendingPathComponent("fixture-original.json")))
        let resetCommitted = operation == .reset && [
            "reset.installing", "journal.cloneReplacement.disk.raw", "journal.replacementMode", "reset.installDisk",
            "journal.cloneReplacement.efi.nvram", "reset.installEFI", "journal.clearRetired", "journal.retired", "journal.cleaned"
        ].contains(point)
        let upgrading = operation == .upgrade || operation == .upgradeWithoutEFI
        // Only a durable committing marker (or later retirement) authorizes keeping the new disk.
        let upgradeCommitted = upgrading && ["upgrade.committing", "journal.retired", "journal.cleaned", "upgrade.committedCleanup"].contains(point)
        if resetCommitted || upgradeCommitted {
            before.baseVersion = newVersion
            before.baseDiskSHA256 = digest(Data(("disk-" + newVersion).utf8))
        }

        let alreadyFixed = before.network == .fixedNode
        let firstBind = operation == .bind || operation == .bindOffline
        let nodeChange = firstBind || operation == .replace
        let nodeCommitted = nodeChange && !["node.intent", "node.secret"].contains(point)
        if nodeCommitted {
            let secret = credential(replacement: true)
            before.network = .fixedNode
            before.proxy = AccountStore.proxyBlock(id: id, node: try NodeURI.parse(secret.exit).get(), secret: secret)
        }
        let noOriginalEFI = operation == .upgradeWithoutEFI || operation == .rollbackWithoutEFI
        return ExpectedState(present: true, config: before, version: try XCTUnwrap(before.baseVersion),
                             network: before.network, secret: before.network == .fixedNode ? credential(replacement: nodeCommitted) : nil,
                             hasEFI: !noOriginalEFI || upgradeCommitted,
                             mustAlreadyBeLocked: alreadyFixed || (firstBind && ["node.lock", "node.config", "node.cleanup"].contains(point)))
    }

    private func recover(_ store: AccountStore, expected: ExpectedState) throws {
        if expected.mustAlreadyBeLocked {
            XCTAssertTrue(store.isFixedNodeLocked(id), "I3 a previously durable lock survives before any recovery load")
        }
        if store.isFixedNodeLocked(id), store.bindingPending(id) {
            XCTAssertThrowsError(try store.load(id), "I3 a pending binding cannot expose the old host_direct config")
        }
        let result = store.recoverInterruptedUpgrades()
        XCTAssertTrue(result.failed.isEmpty && result.bindingFailed.isEmpty && result.resetFailed.isEmpty && result.cleanupFailures.isEmpty)

        let fm = FileManager.default
        let account = store.paths.accountDir(id)
        let names = try fm.contentsOfDirectory(atPath: store.paths.accountsDir.path)
        let secretsDirectory = FileSecretStore(root: store.paths.root).directory
        let secretNames = fm.fileExists(atPath: secretsDirectory.path)
            ? try fm.contentsOfDirectory(atPath: secretsDirectory.path) : []
        XCTAssertEqual(names, expected.present ? [id.rawValue] : [], "I1/I5 account visibility and no orphan directories")
        guard expected.present else {
            XCTAssertTrue(secretNames.isEmpty, "I5 absent account may not own a secret")
            return
        }

        // Inspect raw artifacts first. A normal load can repair a missing lock and mask a bad replay.
        XCTAssertEqual(store.isFixedNodeLocked(id), expected.network == .fixedNode, "I3 persistent lock before load")
        let config = try AccountConfig.decode(Data(contentsOf: store.paths.configFile(id)))
        XCTAssertEqual(config.network, expected.network, "I3 recovered network mode")
        XCTAssertEqual(fm.fileExists(atPath: account.appendingPathComponent("nat-marker").path),
                       expected.network == .hostDirect, "NAT marker follows the recovered mode")
        if let original = expected.config { XCTAssertEqual(config, original, "I2 expected phase configuration") }
        XCTAssertEqual(config.baseVersion, expected.version, "I2 expected disk generation")
        XCTAssertEqual(config.baseDiskSHA256, digest(Data(("disk-" + expected.version).utf8)))
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), Data(("disk-" + expected.version).utf8), "I2 disk bytes")
        if expected.hasEFI {
            XCTAssertEqual(try Data(contentsOf: store.paths.efi(id)), Data(("efi-" + expected.version).utf8), "I2 EFI bytes")
        } else {
            XCTAssertFalse(fm.fileExists(atPath: store.paths.efi(id).path), "I2 initial absence of EFI")
        }
        let loaded = store.loadAllReporting()
        XCTAssertNil(loaded.enumerationError, "I1 account enumeration")
        XCTAssertEqual(loaded.configs, [config], "I1 recoverable cuts must load, without quarantine")
        XCTAssertTrue(loaded.failures.isEmpty, "I1 no silent refusal")
        let secret = try store.secrets.load(id)
        XCTAssertEqual(secret, expected.secret, "I4 phase selects the exact expected credential")
        if let secret {
            let node = try NodeURI.parse(secret.exit).get()
            XCTAssertEqual(config.proxy, AccountStore.proxyBlock(id: id, node: node, secret: secret),
                           "I4 configuration and secret describe the same node")
        }
        XCTAssertEqual(secretNames, secret == nil ? [] : ["\(id.rawValue).json"], "I5 no orphan secrets")
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: account.path).contains { $0.hasSuffix(".retired") || $0 == ".upgrade" || $0 == ".upgrade-old"
            || $0 == ".reset-new" || $0 == ".fixed-node-binding.json" }, "I5 lifecycle journals removed")
    }
}

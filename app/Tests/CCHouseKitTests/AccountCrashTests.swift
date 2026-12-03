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
                let steps = try String(contentsOf: root.appendingPathComponent("checkpoints"), encoding: .utf8)
                    .split(separator: "\n")
                XCTAssertTrue(expectedBoundaries(operation).isSubset(of: steps.map(String.init)), operation.rawValue)
                print("Crash coverage \(operation.rawValue): \(steps.count) checkpoints [\(steps.joined(separator: ", "))]")
                for (index, step) in steps.enumerated() {
                    try withRoot { cut in
                        try seed(cut, for: operation)
                        let crashed = try child(cut, operation, mode: "operate", step: index + 1)
                        XCTAssertEqual(crashed.terminationReason, .uncaughtSignal, "\(operation.rawValue) / \(step)")
                        XCTAssertEqual(crashed.terminationStatus, SIGKILL, "\(operation.rawValue) / \(step)")
                        let recovered = try child(cut, operation, mode: "recover", point: String(step))
                        if recovered.terminationStatus != 0 {
                            let log = try String(contentsOf: cut.appendingPathComponent("recover.log"), encoding: .utf8)
                            XCTFail("\(operation.rawValue) step \(index + 1) \(step): \(log)")
                        }
                    }
                }
            }
        }
    }

    /// The normal test runner calls this without worker arguments.
    func testCrashWorker() throws {
        let env = ProcessInfo.processInfo.environment
        guard let mode = env["CCH_CRASH_WORKER"] else { return }
        let root = URL(fileURLWithPath: try XCTUnwrap(env["CCHOUSE_HOME"]), isDirectory: true)
        let operation = try XCTUnwrap(env["CCH_CRASH_OPERATION"].flatMap(Operation.init(rawValue:)))
        let store = makeStore(root)
        if mode == "recover" {
            let point = try XCTUnwrap(env["CCH_CRASH_POINT"])
            try validate(store, operation: operation, point: point)
            try validate(makeStore(root), operation: operation, point: point) // recovery can run twice
            return
        }

        let killAt = env["CCH_CRASH_STEP"].flatMap(Int.init)
        var steps: [String] = []
        store.diskCheckpoint = { point in
            steps.append(point)
            if steps.count == killAt { kill(getpid(), SIGKILL) }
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
        try installMedia(store, version: "13.20261130.0800")
        if operation == .upgradeWithoutEFI || operation == .rollbackWithoutEFI {
            try FileManager.default.removeItem(at: store.paths.efi(id))
        }
        let fm = FileManager.default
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

    private func validate(_ store: AccountStore, operation: Operation, point: String) throws {
        if store.isFixedNodeLocked(id), store.bindingPending(id) {
            XCTAssertThrowsError(try store.load(id), "I3 a pending binding cannot expose the old host_direct config")
        }
        _ = store.recoverInterruptedUpgrades()
        let fm = FileManager.default
        let account = store.paths.accountDir(id)
        let names = try fm.contentsOfDirectory(atPath: store.paths.accountsDir.path)
        let secretsDirectory = FileSecretStore(root: store.paths.root).directory
        let secretNames = fm.fileExists(atPath: secretsDirectory.path)
            ? try fm.contentsOfDirectory(atPath: secretsDirectory.path) : []
        let loaded = store.loadAllReporting()
        XCTAssertNil(loaded.enumerationError, "I1 account enumeration")
        XCTAssertTrue(names.allSatisfy { $0 == id.rawValue }, "I5 no orphan/staging directories")
        switch operation {
        case .create, .createOffline:
            XCTAssertEqual(names.contains(id.rawValue), point == "create.publish", "create publishes only at rename")
        case .delete, .deleteOffline:
            XCTAssertFalse(names.contains(id.rawValue), "deleted account is gone at every checkpoint after rename")
        default:
            XCTAssertTrue(names.contains(id.rawValue), "I1 established account may not vanish")
        }
        guard names.contains(id.rawValue) else {
            XCTAssertTrue(secretNames.isEmpty, "I5 absent account may not own a secret")
            return
        }
        XCTAssertEqual(loaded.configs.map(\.id), [id], "I1 recoverable cuts must load, without quarantine")
        XCTAssertTrue(loaded.failures.isEmpty, "I1 no silent refusal")
        let config = try XCTUnwrap(loaded.configs.first)
        let disk = try Data(contentsOf: store.paths.disk(id))
        XCTAssertEqual(String(decoding: disk, as: UTF8.self), "disk-\(try XCTUnwrap(config.baseVersion))", "I2 disk and config agree")
        let hadNoEFI = operation == .upgradeWithoutEFI || operation == .rollbackWithoutEFI
        if !hadNoEFI || config.baseVersion == "13.20261130.0800" {
            let efi = try Data(contentsOf: store.paths.efi(id))
            XCTAssertEqual(String(decoding: efi, as: UTF8.self), "efi-\(try XCTUnwrap(config.baseVersion))", "I2 EFI and config agree")
        } else {
            XCTAssertFalse(fm.fileExists(atPath: store.paths.efi(id).path), "I2 rollback restores the original absence of EFI")
        }
        let committedNode = !["node.intent", "node.secret"].contains(point)
        if operation == .bind || operation == .bindOffline {
            XCTAssertEqual(config.network, committedNode ? .fixedNode : (operation == .bind ? .hostDirect : .offline))
        }
        if fm.fileExists(atPath: store.paths.fixedNodeLock(id).path) {
            XCTAssertEqual(config.network, .fixedNode, "I3 fixed-node lock rules out NAT")
        }
        let secret = try store.secrets.load(id)
        XCTAssertEqual(secret != nil, config.network == .fixedNode, "I4 secret iff fixed node")
        if let secret {
            if operation == .replace || operation == .bind || operation == .bindOffline {
                XCTAssertEqual(secret, credential(replacement: committedNode), "node commit point is ready intent")
            }
            let node = try NodeURI.parse(secret.exit).get()
            XCTAssertEqual(config.proxy, AccountStore.proxyBlock(id: id, node: node, secret: secret),
                           "I4 configuration and secret describe the same node")
        }
        XCTAssertEqual(secretNames, secret == nil ? [] : ["\(id.rawValue).json"], "I5 no orphan secrets")
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: account.path).contains { $0.hasSuffix(".retired") || $0 == ".upgrade" || $0 == ".upgrade-old"
            || $0 == ".reset-new" || $0 == ".fixed-node-binding.json" }, "I5 lifecycle journals removed")
    }
}

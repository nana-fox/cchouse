import CCHCore
import CryptoKit
import Darwin
import XCTest
@testable import CCHouseKit

/// Runs the production store in two fresh XCTest processes at each durable cut.
final class AccountCrashTests: XCTestCase {
    private enum Operation: String, CaseIterable {
        case create, createOffline, delete, deleteOffline, deleteRepaired, replace, reset
        case bind, bindOffline, resetWithoutEFI
    }

    private func expectedBoundaries(_ operation: Operation) -> Set<String> {
        switch operation {
        case .create, .createOffline: return ["create.intent", "create.directory", "create.config", "create.prepared", "create.publish"]
        case .delete: return ["delete.intent", "delete.hide", "delete.cleanupReady", "delete.secret", "delete.pluginSecrets", "delete.directory"]
        case .deleteOffline: return ["delete.intent", "delete.hide", "delete.cleanupReady", "delete.secret", "delete.directory"]
        case .deleteRepaired:
            return ["pluginSettings.preserved", "pluginSettings.repaired", "delete.intent", "delete.hide", "delete.cleanupReady",
                    "delete.secret", "delete.pluginSecrets", "delete.directory"]
        case .replace, .bind, .bindOffline:
            return ["node.intent", "node.secret", "node.prepared", "node.ready", "node.promoted", "node.lock", "node.config", "node.cleanup"]
        case .reset, .resetWithoutEFI:
            return ["reset.backupDisk", "reset.prepared", "reset.config", "reset.installing", "reset.installDisk", "reset.installEFI",
                    "media.cleanupReady", "media.backupHidden", "media.backupRemoved"]
        }
    }

    private let id = AccountID("crash-account")!

    private struct Failure: Error {
        let message: String
    }

    private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message: message) }
    }

    private func requireEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) throws {
        if actual != expected { throw Failure(message: "\(message): \(actual) != \(expected)") }
    }

    func testEveryAccountDiskCheckpointSurvivesProcessDeath() throws {
        let workers = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 6))
        let semaphore = DispatchSemaphore(value: workers)
        let queue = DispatchQueue(label: "cchouse.crash-tests", qos: .userInitiated, attributes: .concurrent)
        let group = DispatchGroup()
        let lock = NSLock()
        var summaries: [(Operation, String)] = []
        var failures: [String] = []

        for operation in Operation.allCases {
            group.enter()
            queue.async {
                semaphore.wait()
                defer {
                    semaphore.signal()
                    group.leave()
                }
                do {
                    let summary = try self.runOperation(operation)
                    lock.lock()
                    summaries.append((operation, summary))
                    lock.unlock()
                } catch let error as Failure {
                    lock.lock()
                    failures.append(error.message)
                    lock.unlock()
                } catch {
                    lock.lock()
                    failures.append("\(operation.rawValue): \(error)")
                    lock.unlock()
                }
            }
        }
        group.wait()

        let order = Dictionary(uniqueKeysWithValues: Operation.allCases.enumerated().map { ($1, $0) })
        for (_, line) in summaries.sorted(by: { (order[$0.0] ?? 0) < (order[$1.0] ?? 0) }) {
            print(line)
        }
        for message in failures {
            XCTFail(message)
        }
    }

    private func runOperation(_ operation: Operation) throws -> String {
        var summary = ""
        try withRoot { root in
            try seed(root, for: operation)
            try requireEqual(try child(root, operation, mode: "operate").terminationStatus, 0, "\(operation.rawValue) operate")
            let steps = try checkpoints(in: root, mode: "operate")
            try require(expectedBoundaries(operation).isSubset(of: steps), operation.rawValue)
            var recoveryCuts = 0
            for (index, step) in steps.enumerated() {
                let point = step
                try withRoot { cut in
                    try seed(cut, for: operation)
                    let crashed = try child(cut, operation, mode: "operate", step: index + 1)
                    try assertKill(crashed, "\(operation.rawValue) / \(point)")
                    let recoverySteps = try withCopy(of: cut) { copy in
                        try assertRecovery(copy, operation, point: point)
                        return try checkpoints(in: copy, mode: "recover")
                    }
                    // Start each replay from the same first crash state. Kill recovery itself,
                    // then recover from that cut in another fresh process, with identical expectations.
                    for (retryIndex, recoveryPoint) in recoverySteps.enumerated() {
                        try withCopy(of: cut) { copy in
                            let replay = try child(copy, operation, mode: "recover", step: retryIndex + 1, point: point)
                            try assertKill(replay, "\(operation.rawValue) / \(point) / \(recoveryPoint)")
                            try assertRecovery(copy, operation, point: point)
                        }
                    }
                    recoveryCuts += recoverySteps.count
                }
            }
            summary = "Crash coverage \(operation.rawValue): \(steps.count) operation cuts, \(recoveryCuts) recovery cuts"
        }
        return summary
    }

    private func assertKill(_ process: Process, _ context: String) throws {
        try requireEqual(process.terminationReason, .uncaughtSignal, context)
        try requireEqual(process.terminationStatus, SIGKILL, context)
    }

    private func assertRecovery(_ root: URL, _ operation: Operation, point: String) throws {
        let recovered = try child(root, operation, mode: "recover", point: point)
        if recovered.terminationStatus != 0 {
            let log = try String(contentsOf: root.appendingPathComponent("recover.log"), encoding: .utf8)
            throw Failure(message: "\(operation.rawValue) / \(point): \(log)")
        }
    }

    private func checkpoints(in root: URL, mode: String) throws -> [String] {
        try String(contentsOf: root.appendingPathComponent(mode == "operate" ? "checkpoints" : "recovery-checkpoints"),
                   encoding: .utf8).split(separator: "\n").map(String.init)
    }

    private func withCopy<T>(of original: URL, _ body: (URL) throws -> T) throws -> T {
        let copy = original.deletingLastPathComponent().appendingPathComponent("cchouse-replay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: copy) }
        let fm = FileManager.default
        try fm.copyItem(at: original, to: copy)
        // A replay of this crash must see the same media identity. All recovery writes replace
        // these paths atomically, so hard links keep each replay isolated without changing inodes.
        let source = CCHPaths(root: original), target = CCHPaths(root: copy)
        for (old, new) in [(source.disk(id), target.disk(id)), (source.efi(id), target.efi(id))] where fm.fileExists(atPath: old.path) {
            try fm.removeItem(at: new)
            try fm.linkItem(at: old, to: new)
        }
        return try body(copy)
    }

    func testDesktopGrantSurvivesProcessDeathAtAtomicReplace() throws {
        for point in ["desktop.beforeRename", "desktop.committed"] {
            try withRoot { root in
                let store = makeStore(root)
                try store.prepareDirectories()
                try installMedia(store, version: "13.20261001.1200")
                try create(store, mode: .offline)
                let file = store.paths.accountDesktopAppsFile(id)
                var old = try XCTUnwrap(DesktopAppRegistration.read(in: store.paths.accountDir(id)))
                old.neverAdmitted = false
                old.apps = [.init(version: "1.0", digest: String(repeating: "a", count: 64))]
                try old.writeRenumberedLegacy(to: file)
                let bytes = try Data(contentsOf: file)
                try assertKill(child(root, mode: "grant", point: point), point)
                let fresh = makeStore(root)
                _ = fresh.recoverInterruptedTransactions()
                let inspection = fresh.prepareDesktopRegistration(id)
                if point == "desktop.beforeRename" {
                    guard case .diskMismatch = inspection else { return XCTFail("unexpected grant") }
                    XCTAssertEqual(try Data(contentsOf: file), bytes)
                } else {
                    guard case .matched(let record) = inspection else { return XCTFail("lost committed grant") }
                    XCTAssertNotEqual(record.diskGeneration, old.diskGeneration)
                    XCTAssertEqual(record.accountInstance, old.accountInstance)
                    XCTAssertEqual(record.apps, old.apps)
                    XCTAssertEqual(record.disk, old.disk)
                    XCTAssertFalse(record.neverAdmitted)
                    XCTAssertEqual(getxattr(file.path, "com.cchouse.disk-volume-uuid", nil, 0, 0, 0), 36)
                    XCTAssertEqual(fresh.prepareDesktopRegistration(id), inspection)
                }
            }
        }
    }

    private let browser = AccountTxn.BrowserUpdate(source: "156.0.8078.149-1~deb13u1", target: "156.0.8078.159-1~deb13u1")

    func testBrowserUpdateSurvivesProcessDeathAndRepeatedRecovery() throws {
        for point in ["upgrade.intent", "upgrade.cloned", "prepared", "modified", "committed", "journal.retired"] {
            try withRoot { root in
                let store = makeStore(root)
                try store.prepareDirectories()
                try installMedia(store, version: "13.20261221.1")
                try create(store, mode: .offline)
                let paths = store.paths, disk = paths.disk(id), directory = paths.accountDir(id)
                var expected = try store.load(id)
                var registration = try XCTUnwrap(DesktopAppRegistration.read(in: directory))
                let original = try Data(contentsOf: disk)
                try assertKill(child(root, mode: "browser", point: point), point)
                let preparing = point == "upgrade.intent" || point == "upgrade.cloned"
                let committed = point == "committed" || point == "journal.retired"
                if point != "journal.retired" {
                    let record = try store.journal(id)
                    XCTAssertEqual(record.version, 2)
                    XCTAssertEqual(record.browser, browser)
                    XCTAssertEqual(record.phase, preparing ? .preparing : .prepared)
                    let backup = store.journalDirectory(record).appendingPathComponent("backup.raw")
                    XCTAssertEqual(FileManager.default.fileExists(atPath: backup.path), point != "upgrade.intent")
                    if !preparing && !committed { registration.disk = try DesktopDiskIdentity(disk: backup) }
                }
                if point == "modified" {
                    for cut in ["upgrade.swapped", "upgrade.rebound"] {
                        try assertKill(child(root, mode: "browserRecovery", point: cut), cut)
                        XCTAssertEqual(try DesktopDiskIdentity(disk: disk), registration.disk)
                        XCTAssertTrue(store.transactionPending(id))
                    }
                }
                var bytes = original
                if committed {
                    expected.generation += 1
                    expected.browserVersion = browser.target
                    bytes[0] = 0
                }
                for _ in 0..<2 {
                    let fresh = makeStore(root)
                    XCTAssertTrue(fresh.recoverInterruptedTransactions().failed.isEmpty, point)
                    XCTAssertEqual(try fresh.load(id), expected, point)
                    XCTAssertEqual(try Data(contentsOf: disk), bytes, point)
                    XCTAssertEqual(try DesktopDiskIdentity(disk: disk), registration.disk, point)
                    XCTAssertEqual(try DesktopAppRegistration.read(in: directory), registration, point)
                }
            }
        }
    }

    /// The normal test runner calls this without worker arguments.
    func testCrashWorker() throws {
        let env = ProcessInfo.processInfo.environment
        guard let mode = env["CCH_CRASH_WORKER"] else { return }
        let root = URL(fileURLWithPath: try XCTUnwrap(env["CCHOUSE_HOME"]), isDirectory: true)
        let store = makeStore(root)
        if mode == "browser" || mode == "browserRecovery" {
            let point = try XCTUnwrap(env["CCH_CRASH_POINT"])
            store.diskCheckpoint = { if $0 == point { kill(getpid(), SIGKILL) } }
            if mode == "browser" {
                let owner = try XCTUnwrap(store.reserve(.desktopApps, for: id))
                try store.beginUpgrade(owner, plan: .browser(browser))
                store.diskCheckpoint("prepared")
                _ = try store.upgradeConfig(owner)
                let file = try FileHandle(forWritingTo: store.paths.disk(id))
                try file.write(contentsOf: Data([0]))
                try file.close()
                store.diskCheckpoint("modified")
                try store.commitUpgrade(owner, plan: .browser(browser))
                store.diskCheckpoint("committed")
                _ = try store.recoverAccount(id, owner: owner)
            } else {
                _ = store.recoverInterruptedTransactions()
            }
            return XCTFail("checkpoint was not reached")
        }
        if mode == "grant" {
            let point = try XCTUnwrap(env["CCH_CRASH_POINT"])
            let live = try DesktopDiskIdentity(disk: store.paths.disk(id))
            let grant = try XCTUnwrap(DesktopAppRegistration.Grant(store.prepareDesktopRegistration(id), current: live))
            let owner = try XCTUnwrap(store.reserve(.desktopApps, for: id))
            store.diskCheckpoint = { if $0 == point { kill(getpid(), SIGKILL) } }
            try store.authorizeDesktop(grant, owner: owner)
            return XCTFail("checkpoint was not reached")
        }
        let operation = try XCTUnwrap(env["CCH_CRASH_OPERATION"].flatMap(Operation.init(rawValue:)))
        let killAt = env["CCH_CRASH_STEP"].flatMap(Int.init)
        var steps: [String] = []
        store.diskCheckpoint = { point in
            steps.append(point)
            if steps.count == killAt { kill(getpid(), SIGKILL) }
        }
        if mode == "recover" {
            let point = try XCTUnwrap(env["CCH_CRASH_POINT"])
            let expected = try expectedState(store, operation: operation, point: point)
            var firstReplay: [String] = []
            try withExtendedLifetime(InstanceLock.acquire(store.paths.runDir.appendingPathComponent("app.lock"))) {
                try store.ensureLayout()
                try recover(store, expected: expected)
                try verifyPluginCredential(store, operation: operation, expected: expected)
                firstReplay = steps
                let restarted = makeStore(root)
                try recover(restarted, expected: expected)
                try verifyPluginCredential(restarted, operation: operation, expected: expected)
            }
            try firstReplay.joined(separator: "\n").write(
                to: root.appendingPathComponent("recovery-checkpoints"), atomically: true, encoding: .utf8)
            return
        }

        let secret = credential(replacement: true)
        switch operation {
        case .create: try create(store, mode: .fixedNode)
        case .createOffline: try create(store, mode: .offline)
        case .delete, .deleteOffline: try store.delete(id)
        case .deleteRepaired:
            guard case .repairable(let repair) = store.diagnosePluginSettings(id) else {
                throw Failure(message: "seeded damage must be attributable to the account")
            }
            try store.repairPluginSettings(repair)
            try store.delete(id)
        case .replace, .bind, .bindOffline:
            var config = try store.load(id)
            config.network = .fixedNode
            config.proxy = AccountStore.proxyBlock(id: id, node: try NodeURI.parse(secret.exit).get(), secret: secret)
            try store.bindFixedNode(config, secret: secret)
        case .reset, .resetWithoutEFI: try store.reset(id)
        }
        try steps.joined(separator: "\n").write(to: root.appendingPathComponent("checkpoints"), atomically: true, encoding: .utf8)
    }

    private func child(_ root: URL, _ operation: Operation? = nil, mode: String, step: Int? = nil, point: String? = nil) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["xctest", "-XCTest", "CCHouseKitTests.AccountCrashTests/testCrashWorker", Bundle(for: Self.self).bundleURL.path]
        var env = ProcessInfo.processInfo.environment
        env["CCHOUSE_HOME"] = root.path
        env["CCH_CRASH_WORKER"] = mode
        env["CCH_CRASH_OPERATION"] = operation?.rawValue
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
            throw Failure(message: try String(contentsOf: log, encoding: .utf8))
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
        if operation == .delete || operation == .deleteRepaired {
            var settings = AccountPluginSettings()
            settings.plugins["hello-http"] = .init(enabled: true)
            try settings.write(id, in: store.paths)
            _ = try PluginSecrets(paths: store.paths).create(id, plugin: "hello-http", instance: settings.accountInstanceUUID)
            if operation == .deleteRepaired {
                // Damaged content that still names its instance: the repair may keep that claim.
                let damaged = Data(#"{"version":1,"account_instance_uuid":"\#(settings.accountInstanceUUID)","plugins":{"hello-http":{"enabled":"yes"}}}"#.utf8)
                try FileOps.writeAtomically(damaged, to: store.paths.accountPluginsFile(id), mode: 0o600)
                try damaged.write(to: root.appendingPathComponent("fixture-damaged-plugins.json"))
            }
        }
        try installMedia(store, version: "13.20261130.0800")
        if operation == .resetWithoutEFI {
            try FileManager.default.removeItem(at: store.paths.efi(id))
        }
        let fm = FileManager.default
        if operation == .bind || operation == .bindOffline {
            let marker = store.paths.accountDir(id).appendingPathComponent("nat-marker")
            try fm.createDirectory(at: marker, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        }
    }

    private func installMedia(_ store: AccountStore, version: String) throws {
        let disk = Data(("disk-" + version).utf8)
        let efi = Data(("efi-" + version).utf8)
        try disk.write(to: store.paths.baseDisk)
        try efi.write(to: store.paths.baseEFI)
        try BaseManifest(version: version, diskID: digest(Data(version.utf8)), diskSHA256: digest(disk),
                         diskSize: UInt64(disk.count), efiSHA256: digest(efi)).encoded().write(to: store.paths.baseManifest)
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
        _ = try store.create(id: id, displayName: "Crash", network: mode,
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
        case .create, .createOffline, .delete, .deleteOffline, .deleteRepaired:
            let offline = operation == .createOffline || operation == .deleteOffline
            let creating = operation == .create || operation == .createOffline
            let present = creating ? ["create.publish", "journal.retired", "journal.cleaned"].contains(point)
                : ["pluginSettings.preserved", "pluginSettings.repaired", "delete.credentialIdentity", "delete.intent"].contains(point)
            return ExpectedState(present: present, config: nil, version: oldVersion,
                                 network: offline ? .offline : .fixedNode,
                                 secret: offline ? nil : credential(), hasEFI: true,
                                 mustAlreadyBeLocked: present && !offline)
        default: break
        }

        // All established accounts come from a snapshot captured before performing the operation.
        var before = try AccountConfig.decode(Data(contentsOf: store.paths.root.appendingPathComponent("fixture-original.json")))
        let resetCommitted = (operation == .reset || operation == .resetWithoutEFI) && [
            "reset.installing", "reset.config", "journal.cloneReplacement.disk.raw", "journal.replacementMode", "reset.installDisk",
            "journal.cloneReplacement.efi.nvram", "reset.installEFI", "journal.retired", "journal.cleaned",
            "media.cleanupReady", "media.backupHidden", "media.backupRemoved"
        ].contains(point)
        if resetCommitted {
            before.baseVersion = newVersion
            before.baseDiskSHA256 = digest(Data(("disk-" + newVersion).utf8))
            before.baseDiskID = digest(Data(newVersion.utf8))
            before.generation += 1
        }

        let alreadyFixed = before.network == .fixedNode
        let firstBind = operation == .bind || operation == .bindOffline
        let nodeChange = firstBind || operation == .replace
        let nodeCommitted = nodeChange && !["node.intent", "node.secret", "node.prepared"].contains(point)
        if nodeCommitted {
            let secret = credential(replacement: true)
            before.network = .fixedNode
            before.proxy = AccountStore.proxyBlock(id: id, node: try NodeURI.parse(secret.exit).get(), secret: secret)
            before.generation += 1
        }
        let noOriginalEFI = operation == .resetWithoutEFI
        return ExpectedState(present: true, config: before, version: try XCTUnwrap(before.baseVersion),
                             network: before.network, secret: before.network == .fixedNode ? credential(replacement: nodeCommitted) : nil,
                             hasEFI: !noOriginalEFI || resetCommitted,
                             mustAlreadyBeLocked: alreadyFixed || (firstBind && ["node.lock", "node.config", "node.cleanup"].contains(point)))
    }

    private func recover(_ store: AccountStore, expected: ExpectedState) throws {
        if expected.mustAlreadyBeLocked {
            try require(store.isFixedNodeLocked(id), "I3 a previously durable lock survives before any recovery load")
        }
        if store.isFixedNodeLocked(id), store.bindingPending(id) {
            do {
                _ = try store.load(id)
                throw Failure(message: "I3 a pending binding cannot expose the old host_direct config")
            } catch is Failure {
                throw Failure(message: "I3 a pending binding cannot expose the old host_direct config")
            } catch {}
        }
        let result = store.recoverInterruptedTransactions()
        try require(result.failed.isEmpty && result.bindingFailed.isEmpty && result.resetFailed.isEmpty && result.cleanupFailures.isEmpty,
                    "recovery errors: failed=\(result.failed) binding=\(result.bindingFailed) reset=\(result.resetFailed) cleanup=\(result.cleanupFailures)")

        let fm = FileManager.default
        let account = store.paths.accountDir(id)
        let names = try fm.contentsOfDirectory(atPath: store.paths.accountsDir.path)
        let secretsDirectory = FileSecretStore(root: store.paths.root).directory
        let secretNames = fm.fileExists(atPath: secretsDirectory.path)
            ? try fm.contentsOfDirectory(atPath: secretsDirectory.path).filter { $0 != "plugins" } : []
        try requireEqual(names, expected.present ? [id.rawValue] : [], "I1/I5 account visibility and no orphan directories")
        guard expected.present else {
            try require(secretNames.isEmpty, "I5 absent account may not own a secret")
            return
        }

        // Inspect raw artifacts first. A normal load can repair a missing lock and mask a bad replay.
        try requireEqual(store.isFixedNodeLocked(id), expected.network == .fixedNode, "I3 persistent lock before load")
        let config = try AccountConfig.decode(Data(contentsOf: store.paths.configFile(id)))
        try requireEqual(config.network, expected.network, "I3 recovered network mode")
        try requireEqual(fm.fileExists(atPath: account.appendingPathComponent("nat-marker").path),
                         expected.network == .hostDirect, "NAT marker follows the recovered mode")
        if let original = expected.config { try requireEqual(config, original, "I2 expected phase configuration") }
        try requireEqual(config.baseVersion, expected.version, "I2 expected disk generation")
        try requireEqual(config.baseDiskSHA256, digest(Data(("disk-" + expected.version).utf8)), "I2 base disk digest")
        try requireEqual(config.baseDiskID, digest(Data(expected.version.utf8)), "I2 desktop base identity")
        let desktop = try DesktopAppRegistration.read(in: account)
        try require(desktop?.neverAdmitted == true, "I2 untouched desktop admission")
        // Replay fixtures hard-link the media to preserve its identity across process deaths.
        // Runtime will refuse an app lease on such media, but registration must name this inode.
        var desktopDisk = stat()
        try require(lstat(store.paths.disk(id).path, &desktopDisk) == 0, "I2 stat desktop disk")
        try requireEqual(desktop?.disk.device, desktopDisk.st_dev, "I2 desktop disk device")
        try requireEqual(desktop?.disk.inode, desktopDisk.st_ino, "I2 desktop disk inode")
        try requireEqual(desktop?.disk.birthSeconds, Int64(desktopDisk.st_birthtimespec.tv_sec), "I2 desktop disk birth time")
        try requireEqual(desktop?.disk.birthNanoseconds, desktopDisk.st_birthtimespec.tv_nsec, "I2 desktop disk birth time ns")
        try requireEqual(try Data(contentsOf: store.paths.disk(id)), Data(("disk-" + expected.version).utf8), "I2 disk bytes")
        if expected.hasEFI {
            try requireEqual(try Data(contentsOf: store.paths.efi(id)), Data(("efi-" + expected.version).utf8), "I2 EFI bytes")
        } else {
            try require(!fm.fileExists(atPath: store.paths.efi(id).path), "I2 initial absence of EFI")
        }
        let loaded = store.loadAllReporting()
        try require(loaded.enumerationError == nil, "I1 account enumeration")
        try requireEqual(loaded.configs, [config], "I1 recoverable cuts must load, without quarantine")
        try require(loaded.failures.isEmpty, "I1 no silent refusal")
        let secret = try store.secrets.load(id)
        try requireEqual(secret, expected.secret, "I4 phase selects the exact expected credential")
        if let secret {
            let node = try NodeURI.parse(secret.exit).get()
            try requireEqual(config.proxy, AccountStore.proxyBlock(id: id, node: node, secret: secret),
                             "I4 configuration and secret describe the same node")
        }
        try requireEqual(secretNames, secret == nil ? [] : ["\(id.rawValue).json"], "I5 no orphan secrets")
        try require(!fm.fileExists(atPath: account.appendingPathComponent("recovery").path), "I5 recovery backups removed")
    }

    private func verifyPluginCredential(_ store: AccountStore, operation: Operation, expected: ExpectedState) throws {
        guard operation == .delete || operation == .deleteRepaired else { return }
        let credential = try PluginSecrets(paths: store.paths).load(id, plugin: "hello-http")
        if operation == .deleteRepaired, expected.present,
           case .corrupt(let damaged) = AccountPluginSettings.inspect(id, in: store.paths) {
            // Interrupted before the replacement: the confirmed original and its credential remain.
            let original = try Data(contentsOf: store.paths.root.appendingPathComponent("fixture-damaged-plugins.json"))
            try requireEqual(damaged, original, "repair kept the damaged original")
            try require(credential != nil, "interrupted repair kept the credential")
            return
        }
        if expected.present {
            guard case .available(let config) = AccountPluginSettings.read(id, in: store.paths) else {
                throw Failure(message: "delete rollback lost extension intent")
            }
            try require(credential?.accountInstanceUUID == config.accountInstanceUUID, "delete rollback lost credential")
        } else {
            try require(credential == nil, "committed delete left credential")
        }
    }
}

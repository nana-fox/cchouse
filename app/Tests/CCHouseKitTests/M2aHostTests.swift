import CCHCore
import CryptoKit
import Darwin
import XCTest
@testable import CCHouseKit

private func tempStore() throws -> AccountStore {
    let store = AccountStore(paths: CCHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cch-m2a-\(UUID().uuidString)")))
    try store.prepareDirectories()
    return store
}

/// Tiny stand-in golden image (clonefile works on any file) with an optional manifest.
private func installBase(_ store: AccountStore, capabilities: [String]?) throws {
    let disk = Data("disk".utf8), efi = Data("efi".utf8)
    try disk.write(to: store.paths.baseDisk)
    try efi.write(to: store.paths.baseEFI)
    try? FileManager.default.removeItem(at: store.paths.baseManifest)
    if let capabilities {
        func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        try JSONSerialization.data(withJSONObject: [
            "name": "debian13-arm64", "capabilities": capabilities,
            "disk": ["sha256": digest(disk), "size_bytes": disk.count], "efi": ["sha256": digest(efi)],
        ]).write(to: store.paths.baseManifest)
    }
}

final class NetworkLockTests: XCTestCase {
    private let id = AccountID("cc01")!

    private func config(_ mode: NetworkMode, proxy: Bool) -> AccountConfig {
        AccountConfig(id: id, displayName: "x", macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 2048,
                      network: mode,
                      proxy: proxy ? .init(mode: "single", proto: "socks5", endpointLabel: "x", keychainRef: "r") : nil,
                      lastProbe: nil, sharedFolders: [], createdAt: Date(), machineIdB64: "AAAA")
    }

    /// host_direct / offline may upgrade to fixed_node; nothing ever goes back.
    func testStoreEnforcesOneWayLock() throws {
        let store = try tempStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)

        try store.save(config(.hostDirect, proxy: false))
        XCTAssertFalse(store.isFixedNodeLocked(id))
        XCTAssertThrowsError(try store.save(config(.fixedNode, proxy: false))) // fixed_node needs a node
        XCTAssertThrowsError(try store.save(config(.offline, proxy: false)))
        XCTAssertThrowsError(try store.save(config(.fixedNode, proxy: true)))
        try store.bindFixedNode(config(.fixedNode, proxy: true), secret: ProxySecret(exit: "socks5://192.0.2.1:1080"))
        XCTAssertTrue(store.isFixedNodeLocked(id))
        for back in [NetworkMode.hostDirect, .offline] {
            XCTAssertThrowsError(try store.save(config(back, proxy: false))) { error in
                guard case AccountStore.StoreError.lockViolation = error else { return XCTFail("\(error)") }
            }
        }
        XCTAssertEqual(try store.load(id).network, .fixedNode)
    }

    /// The lock does not trust config.json: hand-editing it back to host_direct (or deleting it) is refused.
    func testLockFileSurvivesConfigTampering() throws {
        let store = try tempStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)
        try store.save(config(.fixedNode, proxy: true))
        let lock = store.paths.fixedNodeLock(id)
        let mode = try FileManager.default.attributesOfItem(atPath: lock.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)

        // Cold start after a hand edit of config.json.
        try config(.hostDirect, proxy: false).encoded().write(to: store.paths.configFile(id))
        XCTAssertThrowsError(try store.load(id)) { error in
            guard case AccountStore.StoreError.lockViolation(_, .hostDirect) = error else { return XCTFail("\(error)") }
        }
        let report = store.loadAllReporting()
        XCTAssertTrue(report.configs.isEmpty)
        XCTAssertEqual(report.failures.map(\.0), [id])
        // Save is refused too, even with the tampered on-disk config (no "current fixed_node" to compare against).
        XCTAssertThrowsError(try store.save(config(.hostDirect, proxy: false)))
        try FileManager.default.removeItem(at: store.paths.configFile(id))
        XCTAssertThrowsError(try store.save(config(.offline, proxy: false)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lock.path))
    }

    /// A fixed_node config without its lock (pre-lock app, crash between the two writes) gets locked on load.
    func testLoadHealsMissingLock() throws {
        let store = try tempStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)
        try config(.fixedNode, proxy: true).encoded().write(to: store.paths.configFile(id))
        XCTAssertFalse(store.isFixedNodeLocked(id))
        XCTAssertEqual(try store.load(id).network, .fixedNode)
        XCTAssertTrue(store.isFixedNodeLocked(id))
    }

    func testCreateRequiresNodeOnlyForFixedNode() throws {
        let store = try tempStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        XCTAssertThrowsError(try store.create(id: AccountID("cc02")!, displayName: "y", tier: .standard, network: .fixedNode,
                                              node: nil, secret: nil, probe: nil)) { error in
            guard case AccountStore.StoreError.missingNode = error else { return XCTFail("\(error)") }
        }
    }
}

final class BaseCapabilityTests: XCTestCase {
    func testAllCloneOperationsRejectOutdatedRuntimeBeforeWriting() throws {
        let store = try tempStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let id = AccountID("existing")!
        let new = AccountID("new")!
        try installBase(store, capabilities: BaseManifest.required.map(\.rawValue))
        _ = try store.create(id: id, displayName: "existing", tier: .light, network: .offline,
                             node: nil, secret: nil, probe: nil)
        let config = try Data(contentsOf: store.paths.configFile(id))
        let before = Data("account files".utf8)
        try before.write(to: store.paths.disk(id))
        try installBase(store, capabilities: ["share_bind", "display_scale", "netmode_dhcp"])
        for clone in [
            { try store.create(id: new, displayName: "new", tier: .light, network: .offline, node: nil, secret: nil, probe: nil) },
            { try store.reset(id) },
        ] {
            XCTAssertThrowsError(try clone()) { error in
                guard case AccountStore.StoreError.baseTooOld = error else { return XCTFail("\(error)") }
                XCTAssertTrue(String(describing: error).contains("更新运行环境"))
            }
        }
        let hash = String(repeating: "a", count: 64)
        let target = try XCTUnwrap(AccountStore.UpgradeTarget(base: .init(version: "test", builtAt: nil,
                                      capabilities: BaseManifest.required, diskSHA256: hash, efiSHA256: hash)))
        XCTAssertThrowsError(try store.beginUpgrade(id, confirmedTarget: target)) { error in
            guard case AccountStore.StoreError.upgradeTargetChanged = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.accountDir(new).path))
        XCTAssertNil(store.upgradeState(id))
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), before)
        XCTAssertEqual(try Data(contentsOf: store.paths.configFile(id)), config)
    }

    func testHostDirectNeedsNetmodeDHCPBase() throws {
        let store = try tempStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        for old in [nil, ["share_bind"]] as [[String]?] {
            try installBase(store, capabilities: old)
            XCTAssertThrowsError(try store.create(id: AccountID("nat")!, displayName: "n", tier: .light, network: .hostDirect,
                                                  node: nil, secret: nil, probe: nil)) { error in
                guard case AccountStore.StoreError.baseTooOld = error else { return XCTFail("\(error)") }
                XCTAssertTrue(String(describing: error).contains("更新运行环境"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.accountDir(AccountID("nat")!).path))
        }
        try installBase(store, capabilities: BaseManifest.required.map(\.rawValue))
        let nat = try store.create(id: AccountID("nat")!, displayName: "n", tier: .light, network: .hostDirect,
                                   node: nil, secret: nil, probe: nil)
        XCTAssertEqual(nat.guestCapabilities, BaseManifest.required)
        XCTAssertEqual(try store.load(nat.id).shareRoot, FolderPolicy.guestShareRoot)
    }

    /// A clone of an old base keeps /mnt/share/<alias>; 重置环境 onto a new base moves it to ~/share/<alias>.
    func testResetAdoptsNewBaseCapabilities() throws {
        let store = try tempStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let id = AccountID("old")!
        // Seed an existing pre-capability clone directly, since creating a new one is now prohibited.
        var c = AccountConfig(id: id, displayName: "o", macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 2048,
                              network: .offline, proxy: nil, machineIdB64: "AAAA")
        try store.save(c)
        try Data("old disk".utf8).write(to: store.paths.disk(id))
        try Data("old EFI".utf8).write(to: store.paths.efi(id))
        c.sharedFolders = [.init(id: "proj-1", hostPath: "/Users/x/app", guestMount: "\(c.shareRoot)/app")]
        try store.save(c)
        XCTAssertEqual(try store.load(c.id).sharedFolders.map(\.guestMount), ["/mnt/share/app"])

        try installBase(store, capabilities: BaseManifest.required.map(\.rawValue))
        let fresh = try store.reset(c.id)
        XCTAssertEqual(fresh.guestCapabilities, BaseManifest.required)
        XCTAssertEqual(fresh.sharedFolders.map(\.guestMount), ["/home/claude/share/app"])
        XCTAssertEqual(try store.load(c.id), fresh)
    }
}

final class DefaultAccountPersistenceTests: XCTestCase {
    func testFailedStateWriteLeavesMemoryAndDiskUnchanged() throws {
        let store = try tempStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        var state = GlobalState(defaultAccount: AccountID("a1"))
        XCTAssertTrue(try AppModel.commitDefault(AccountID("b2")!, state: &state, store: store))
        XCTAssertEqual(state.defaultAccount?.rawValue, "b2")
        XCTAssertEqual(store.loadState().defaultAccount?.rawValue, "b2")
        XCTAssertFalse(try AppModel.commitDefault(AccountID("b2")!, state: &state, store: store)) // no-op, no write

        // state.json can no longer be replaced: a non-empty directory sits in its place.
        try FileManager.default.removeItem(at: store.paths.stateFile)
        try FileManager.default.createDirectory(at: store.paths.stateFile, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: store.paths.stateFile.appendingPathComponent("keep"))
        XCTAssertThrowsError(try AppModel.commitDefault(AccountID("c3")!, state: &state, store: store))
        XCTAssertEqual(state.defaultAccount?.rawValue, "b2") // memory not advanced past what disk holds
        XCTAssertThrowsError(try store.writeState(state))
    }
}

final class XrayPidfileTests: XCTestCase {
    private func makeRun() throws -> URL {
        let run = FileManager.default.temporaryDirectory.appendingPathComponent("cch-run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        return run
    }

    /// A process launched from a binary literally named `xray` (a copy of /bin/sleep).
    private func fakeXray(in dir: URL) throws -> Process {
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let exe = bin.appendingPathComponent("xray")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: exe.path)
        let p = Process()
        p.executableURL = exe; p.arguments = ["30"]
        try p.run()
        return p
    }

    private func waitIdentity(_ pid: pid_t) -> XraySupervisor.ProcessIdentity? {
        for _ in 0..<100 { if let id = XraySupervisor.identity(of: pid) { return id }; usleep(10_000) }
        return nil
    }

    func testReapKillsOnlyTheExactInstance() throws {
        let run = try makeRun()
        defer { try? FileManager.default.removeItem(at: run) }
        let work = run.appendingPathComponent("w")
        let p = try fakeXray(in: work)
        defer { if p.isRunning { p.terminate() } }
        let live = try XCTUnwrap(waitIdentity(p.processIdentifier))
        XCTAssertEqual((live.path as NSString).lastPathComponent, "xray")

        // Same pid + path but another start time (= a reused pid): never killed.
        var reused = live; reused.startUsec = live.startUsec == 0 ? 1 : 0
        try Data(reused.pidfileText.utf8).write(to: XraySupervisor.pidfile(runDir: run, owner: "a"))
        // Pre-identity two-line pidfile: unverifiable, never killed.
        try Data("\(live.pid)\n\(live.path)\n".utf8).write(to: XraySupervisor.pidfile(runDir: run, owner: "b"))
        XCTAssertEqual(XraySupervisor.reapOrphans(runDir: run), [])
        XCTAssertTrue(p.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: XraySupervisor.pidfile(runDir: run, owner: "a").path))

        // The exact instance (pid + start time + path) is reaped.
        try Data(live.pidfileText.utf8).write(to: XraySupervisor.pidfile(runDir: run, owner: "c"))
        XCTAssertEqual(XraySupervisor.reapOrphans(runDir: run), [live.pid])
        p.waitUntilExit()
        XCTAssertFalse(p.isRunning)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: run.path).filter { $0.hasSuffix(".pid") }, [])
    }

    /// A pidfile whose pid now runs something other than the recorded xray binary is removed, never killed.
    func testReapNeverKillsForeignProcess() throws {
        let run = try makeRun()
        defer { try? FileManager.default.removeItem(at: run) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep"); p.arguments = ["30"]
        try p.run()
        defer { p.terminate() }
        let live = try XCTUnwrap(waitIdentity(p.processIdentifier))
        var claimed = live; claimed.path = "/opt/cch/bin/xray"
        try Data(claimed.pidfileText.utf8).write(to: XraySupervisor.pidfile(runDir: run, owner: "cc01"))
        try Data(live.pidfileText.utf8).write(to: run.appendingPathComponent("xray-wizard.pid")) // basename is not xray
        try Data("garbage".utf8).write(to: run.appendingPathComponent("xray-bad.pid"))
        XCTAssertEqual(XraySupervisor.reapOrphans(runDir: run), [])
        XCTAssertTrue(p.isRunning)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: run.path), [])
    }

    func testReadPidfile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cch-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("4242\n1796000000.123456\n/x/bin/xray\n".utf8).write(to: url)
        XCTAssertEqual(XraySupervisor.readPidfile(url),
                       .init(pid: 4242, startSec: 1_796_000_000, startUsec: 123_456, path: "/x/bin/xray"))
        for bad in ["4242\n/x/bin/xray\n", "1\n1796000000.1\n/x/bin/xray\n", "4242\n0.0\n/x/bin/xray\n", "4242\nabc\n/x/bin/xray\n"] {
            try Data(bad.utf8).write(to: url)
            XCTAssertNil(XraySupervisor.readPidfile(url), bad)
        }
    }
}

final class BoundaryOrderTests: XCTestCase {
    private func config(_ id: String, _ mode: NetworkMode) -> AccountConfig {
        AccountConfig(id: AccountID(id)!, displayName: id, macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 2048,
                      network: mode,
                      proxy: mode == .fixedNode ? .init(mode: "single", proto: "socks5", endpointLabel: "x", keychainRef: "r") : nil,
                      createdAt: Date(), machineIdB64: "AAAA")
    }

    /// A config copied into another account's directory cannot borrow that directory's disk / lock.
    func testLoadRejectsConfigIdNotMatchingDirectory() throws {
        let store = try tempStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let (a, b) = (AccountID("cc01")!, AccountID("cc02")!)
        for id in [a, b] { try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true) }
        try store.save(config("cc01", .hostDirect))
        try FileManager.default.copyItem(at: store.paths.configFile(a), to: store.paths.configFile(b))
        XCTAssertThrowsError(try store.load(b)) { error in
            guard case AccountStore.StoreError.idMismatch(dir: b, config: a) = error else { return XCTFail("\(error)") }
        }
        let report = store.loadAllReporting()
        XCTAssertEqual(report.configs.map(\.id), [a])
        XCTAssertEqual(report.failures.map(\.0), [b])
    }

    /// Upgrading to fixed_node writes the lock first: if the lock cannot be written, config.json is untouched.
    func testFailedLockWriteLeavesConfigUnchanged() throws {
        let store = try tempStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let id = AccountID("cc01")!
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)
        try store.save(config("cc01", .hostDirect))
        let before = try Data(contentsOf: store.paths.configFile(id))
        // The lock path is occupied by a non-empty directory: the atomic rename onto it fails.
        try FileManager.default.createDirectory(at: store.paths.fixedNodeLock(id), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: store.paths.fixedNodeLock(id).appendingPathComponent("keep"))
        XCTAssertThrowsError(try store.save(config("cc01", .fixedNode)))
        XCTAssertEqual(try Data(contentsOf: store.paths.configFile(id)), before)
        XCTAssertEqual(try AccountConfig.decode(before).network, .hostDirect)
    }

    /// The config write of a host_direct → fixed_node upgrade fails: the lock that save just created is
    /// rolled back, so the account is not pinned to a mode its config never reached.
    func testFailedConfigWriteRollsBackNewLock() throws {
        let store = try tempStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let id = AccountID("cc01")!
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)
        try store.save(config("cc01", .hostDirect))
        // config.json can no longer be replaced: a non-empty directory sits in its place.
        try FileManager.default.removeItem(at: store.paths.configFile(id))
        try FileManager.default.createDirectory(at: store.paths.configFile(id), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: store.paths.configFile(id).appendingPathComponent("keep"))
        XCTAssertThrowsError(try store.save(config("cc01", .fixedNode)))
        XCTAssertFalse(store.isFixedNodeLocked(id))

        // An existing lock is never rolled back by a failed save.
        try FileManager.default.removeItem(at: store.paths.configFile(id))
        try store.save(config("cc01", .fixedNode))
        try FileManager.default.removeItem(at: store.paths.configFile(id))
        try FileManager.default.createDirectory(at: store.paths.configFile(id).appendingPathComponent("keep"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.save(config("cc01", .fixedNode)))
        XCTAssertTrue(store.isFixedNodeLocked(id))
    }

    /// One owner per data root; a second acquirer (a second app instance) is refused before it can reap anything.
    func testInstanceLockIsExclusive() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cch-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("app.lock")
        var first: InstanceLock? = try InstanceLock.acquire(url)
        XCTAssertNotNil(first)
        XCTAssertThrowsError(try InstanceLock.acquire(url)) { XCTAssertTrue($0 is InstanceLock.Busy, "\($0)") }
        first = nil // owner exits: the kernel releases the lock
        XCTAssertNoThrow(try InstanceLock.acquire(url))
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    /// The auto-default lives only in memory when its write failed: `cch use <same id>` must still persist.
    func testCommitDefaultDedupesAgainstDiskNotMemory() throws {
        let store = try tempStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        var state = GlobalState(defaultAccount: AccountID("a1")) // normalizeDefault set it, write failed
        XCTAssertNil(store.loadState().defaultAccount)
        XCTAssertTrue(try AppModel.commitDefault(AccountID("a1")!, state: &state, store: store))
        XCTAssertEqual(store.loadState().defaultAccount?.rawValue, "a1")
        XCTAssertFalse(try AppModel.commitDefault(AccountID("a1")!, state: &state, store: store))
    }
}

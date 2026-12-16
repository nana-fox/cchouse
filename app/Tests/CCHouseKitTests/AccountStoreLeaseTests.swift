import CCHCore
import CryptoKit
import XCTest
@testable import CCHouseKit

final class AccountStoreLeaseTests: XCTestCase {
    private let id = AccountID("leases")!
    private let original = Data("original".utf8)
    private let target = String(repeating: "a", count: 64)

    private func fixture() throws -> AccountStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let hash = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        try original.write(to: paths.baseDisk)
        try original.write(to: paths.baseEFI)
        try BaseManifest(version: "13.20261204.1", diskID: hash, diskSHA256: hash,
                         diskSize: UInt64(original.count), efiSHA256: hash).encoded().write(to: paths.baseManifest)
        _ = try store.create(id: id, displayName: "租约", network: .offline, node: nil, secret: nil, probe: nil)
        return store
    }

    private func prepareUpgrade(_ store: AccountStore) throws -> (AccountTxn.Permit, URL) {
        let permit = try XCTUnwrap(store.reserve(.desktopApps, for: id))
        let directory = try store.beginUpgrade(permit, target: target)
        let journal = store.paths.accountsDir.appendingPathComponent(".txn/leases/op.json")
        XCTAssertEqual(directory.appendingPathComponent("op.json").path, journal.path)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        XCTAssertEqual(fields["version"] as? Int, 1)
        XCTAssertEqual(fields["account_id"] as? String, id.rawValue)
        XCTAssertEqual(fields["op_id"] as? String, permit.id.uuidString)
        XCTAssertEqual(fields["kind"] as? String, "desktopApps")
        XCTAssertEqual(fields["phase"] as? String, "prepared")
        XCTAssertNotNil(fields["upgrade"])
        let file = try FileHandle(forWritingTo: store.paths.disk(id))
        defer { try? file.close() }
        try file.write(contentsOf: Data("modified".utf8))
        return (permit, journal)
    }

    func testQuitRevokesAllPermitsButLeavesV1JournalForRelaunch() throws {
        let store = try fixture()
        let other = AccountID("other")!
        let config = try store.create(id: other, displayName: "空闲", network: .offline, node: nil, secret: nil, probe: nil)
        let second = try XCTUnwrap(store.reserve(.restart, for: other))
        let (owner, journal) = try prepareUpgrade(store)
        let bytes = try Data(contentsOf: journal)
        XCTAssertEqual(store.state(of: id), .operating(owner))
        XCTAssertEqual(store.state(of: id, owner: owner), .blocked(.desktopApps))
        XCTAssertEqual(store.state(of: other), .operating(second))

        store.closeAccountWrites()
        XCTAssertFalse(store.accountWritesOpen)
        XCTAssertEqual(store.state(of: id), .blocked(.desktopApps))
        XCTAssertEqual(store.state(of: other), .idle)
        XCTAssertNil(store.reserve(.reset, for: other))
        XCTAssertThrowsError(try store.save(config)) { error in
            guard case AccountStore.StoreError.quitting = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try store.recoverAccount(id, owner: owner)) { error in
            guard case AccountStore.StoreError.quitting = error else { return XCTFail("\(error)") }
        }
        _ = store.recoverInterruptedTransactions()
        XCTAssertEqual(try Data(contentsOf: journal), bytes)
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), Data("modified".utf8))

        let fresh = AccountStore(paths: store.paths)
        XCTAssertTrue(fresh.recoverInterruptedTransactions().failed.isEmpty)
        XCTAssertFalse(fresh.transactionPending(id))
        XCTAssertEqual(fresh.state(of: id), .idle)
        XCTAssertEqual(try Data(contentsOf: fresh.paths.disk(id)), original)
    }

    func testCommittedV1DesktopAppsJournalSettlesWithoutSwappingDiskOrReleasingOwner() throws {
        let store = try fixture()
        let before = try store.load(id)
        let (owner, _) = try prepareUpgrade(store)
        XCTAssertEqual(try store.upgradeConfig(owner), before)
        try store.commitUpgrade(owner, target: target)
        let disk = try DesktopDiskIdentity(disk: store.paths.disk(id))
        var replay: AccountTxn.State?
        store.diskCheckpoint = { [unowned store] step in
            if step == "journal.retired" { replay = store.state(of: owner.account) }
        }
        let after = try XCTUnwrap(store.recoverAccount(id, owner: owner))
        XCTAssertEqual(replay, .recovering(owner.id))
        XCTAssertEqual(after.generation, before.generation + 1)
        XCTAssertEqual(after.effectiveBaseDiskID, target)
        XCTAssertEqual(try DesktopDiskIdentity(disk: store.paths.disk(id)), disk)
        XCTAssertFalse(store.transactionPending(id))
        XCTAssertEqual(store.state(of: id), .operating(owner))
        store.release(owner)
        XCTAssertEqual(store.state(of: id), .idle)
    }

    private final class Machine {
        var stopped = false
    }

    @MainActor
    func testClaimBlocksResetAndDeletionBeforeJournalPublication() throws {
        let store = try fixture()
        let disk = try DesktopDiskIdentity(disk: store.paths.disk(id))
        let machine = Machine()
        MediaOccupancy.shared.hold(instance: ObjectIdentifier(machine), media: [store.paths.disk(id)],
                                   permit: nil, retaining: [machine], isTerminal: { machine.stopped })
        defer {
            machine.stopped = true
            MediaOccupancy.shared.refresh()
        }
        XCTAssertThrowsError(try store.reset(id)) { error in
            guard case AccountStore.StoreError.mediaInUse(self.id) = error else { return XCTFail("\(error)") }
        }
        let owner = try XCTUnwrap(store.reserve(.desktopApps, for: id))
        XCTAssertThrowsError(try store.beginUpgrade(owner, target: target)) { error in
            guard case AccountStore.StoreError.mediaInUse(self.id) = error else { return XCTFail("\(error)") }
        }
        store.release(owner)
        XCTAssertThrowsError(try store.delete(id)) { error in
            guard case AccountStore.StoreError.mediaInUse(self.id) = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try DesktopDiskIdentity(disk: store.paths.disk(id)), disk)
        XCTAssertFalse(store.transactionPending(id))
    }

    @MainActor
    func testClaimBlocksSessionAndStartupReplayUntilStopConfirmed() throws {
        let store = try fixture()
        let (owner, journal) = try prepareUpgrade(store)
        let bytes = try Data(contentsOf: journal)
        let disk = try DesktopDiskIdentity(disk: store.paths.disk(id))
        let machine = Machine()
        MediaOccupancy.shared.hold(instance: ObjectIdentifier(machine), media: [store.paths.accountDir(id)],
                                   permit: owner, retaining: [machine], isTerminal: { machine.stopped })
        defer {
            machine.stopped = true
            MediaOccupancy.shared.refresh()
        }
        XCTAssertThrowsError(try store.commitUpgrade(owner, target: target)) { error in
            guard case AccountStore.StoreError.mediaInUse(self.id) = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try store.recoverAccount(id, owner: owner)) { error in
            guard case AccountStore.StoreError.mediaInUse(self.id) = error else { return XCTFail("\(error)") }
        }
        let fresh = AccountStore(paths: store.paths)
        let failure = try XCTUnwrap(fresh.recoverInterruptedTransactions().failed.first)
        guard case AccountStore.StoreError.mediaInUse(id) = failure.1 else { return XCTFail("\(failure.1)") }
        XCTAssertEqual(try Data(contentsOf: journal), bytes)
        XCTAssertEqual(try DesktopDiskIdentity(disk: store.paths.disk(id)), disk)

        machine.stopped = true
        MediaOccupancy.shared.refresh()
        XCTAssertNotNil(try store.recoverAccount(id, owner: owner))
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), original)
        XCTAssertFalse(store.transactionPending(id))
    }
}

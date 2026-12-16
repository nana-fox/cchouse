import CCHCore
import CryptoKit
import Virtualization
import XCTest
@testable import CCHouseKit

/// #480: one writable-disk stop proof across the ordinary VM and `ProvisioningVM`.
@MainActor
final class VMStopProofTests: XCTestCase {
    private let id = AccountID("stopproof")!
    private let original = Data("original".utf8)

    /// Stands in for a VZ instance whose stop has not been confirmed.
    final class UnstoppedMachine {
        var stopped = false
    }

    private func fixture() throws -> AccountStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("stop-proof-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: FileSecretStore(root: root))
        try store.prepareDirectories()
        let hash = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        try original.write(to: paths.baseDisk)
        try original.write(to: paths.baseEFI)
        try BaseManifest(version: "13.20261204.1", diskID: hash, diskSHA256: hash,
                         diskSize: UInt64(original.count), efiSHA256: hash).encoded().write(to: paths.baseManifest)
        _ = try store.create(id: id, displayName: "停净", network: .offline, node: nil, secret: nil, probe: nil)
        return store
    }

    private func runtime(_ store: AccountStore) throws -> AccountRuntime {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: file))
        let rt = AccountRuntime(config: try store.load(id), store: store)
        rt.upgradeManifest = { manifest }
        rt.prepareUpgradePackages = { _ in true }
        return rt
    }

    private func settle(_ machine: UnstoppedMachine) {
        machine.stopped = true
        MediaOccupancy.shared.refresh()
    }

    /// Runs the maintenance boot to the point where `ProvisioningVM` could not confirm the stop:
    /// the disk was written, the instance is claimed and `.stopUnconfirmed` is thrown.
    private func wedgeUpgrade(_ store: AccountStore, _ rt: AccountRuntime,
                              _ machine: UnstoppedMachine) async throws -> (runs: () -> Int, error: String?) {
        var runs = 0
        let accountDir = store.paths.accountDir(id), disk = store.paths.disk(id)
        rt.runUpgradeForTesting = { _ in
            runs += 1
            let handle = try FileHandle(forWritingTo: disk)
            try handle.write(contentsOf: Data("modified".utf8))
            try handle.close()
            await MainActor.run {
                _ = MediaOccupancy.shared.hold(instance: ObjectIdentifier(machine), media: [accountDir], permit: nil,
                                               retaining: [machine], isTerminal: { machine.stopped })
            }
            throw ProvisioningError.stopUnconfirmed
        }
        let done = expectation(description: "upgrade settles once")
        var message: String?
        rt.start { result in
            if case .failure(let error) = result { message = String(describing: error) }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        return ({ runs }, message)
    }

    func testStopUnconfirmedIsDistinctFromTimeout() {
        XCTAssertNotEqual(ProvisioningError.stopUnconfirmed.localizedDescription,
                          ProvisioningError.timedOut.localizedDescription)
    }

    func testUnstoppedUpgradeRefusesRecoveryKeepsPermitAndRecoversOnLateStop() async throws {
        let store = try fixture(), rt = try runtime(store), machine = UnstoppedMachine()
        defer { settle(machine) }
        let (runs, message) = try await wedgeUpgrade(store, rt, machine)
        XCTAssertEqual(message, "环境未能停止，请重启 cchouse")
        XCTAssertEqual(runs(), 1)

        // Non-exit: the journal, the modified disk, the permit and the disk claim all stay.
        let permit = try XCTUnwrap(rt.operation, "the unstopped upgrade must keep its permit")
        XCTAssertEqual(permit.kind, .desktopApps)
        XCTAssertTrue(store.transactionPending(id))
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), Data("modified".utf8))
        XCTAssertTrue(MediaOccupancy.shared.occupies(store.paths.disk(id)))
        XCTAssertThrowsError(try store.recoverAccount(id, owner: permit)) { error in
            guard case AccountStore.StoreError.mediaInUse = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), Data("modified".utf8), "no disk swap")
        XCTAssertTrue(rt.stopWedged)
        XCTAssertEqual(rt.vmState, .stopping)
        XCTAssertFalse(rt.isUpgrading, "no task is left alive to stand in for the lock")
        XCTAssertFalse(rt.canJoinUpgrade)
        XCTAssertEqual(rt.lifecycleRefusal, "环境未能停止，请重启 cchouse")
        XCTAssertNil(rt.beginOperation(.reset))

        // A forced stop outside quit cannot release the permit early.
        var forcedCompletion = false
        XCTAssertFalse(rt.stop(force: true) { forcedCompletion = true })
        XCTAssertFalse(forcedCompletion)
        XCTAssertEqual(rt.operation, permit)

        // A new start neither joins nor re-runs the unstopped VM.
        var refused: String?
        rt.start { if case .failure(let error) = $0 { refused = String(describing: error) } }
        XCTAssertEqual(refused, "环境未能停止，请重启 cchouse")
        XCTAssertEqual(runs(), 1)

        // The late terminal state, with writes open and the same owner, recovers exactly once.
        settle(machine)
        XCTAssertFalse(MediaOccupancy.shared.occupies(store.paths.disk(id)))
        XCTAssertFalse(store.transactionPending(id))
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), original)
        XCTAssertNil(rt.operation)
        XCTAssertFalse(rt.stopWedged)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertNil(rt.lifecycleRefusal)
    }

    func testQuitRevokesWritesKeepsClaimExitsBoundedAndLeavesJournalForLaunch() async throws {
        let store = try fixture(), rt = try runtime(store), machine = UnstoppedMachine()
        defer { settle(machine) }
        _ = try await wedgeUpgrade(store, rt, machine)
        XCTAssertNotNil(rt.operation)

        // account-txn: quit closes writes and clears owners first, then closes admission.
        store.closeAccountWrites()
        rt.closeAdmission()
        XCTAssertNil(rt.operation, "quit revokes the write permit immediately")
        XCTAssertFalse(store.accountWritesOpen)
        XCTAssertTrue(MediaOccupancy.shared.occupies(store.paths.accountDir(id)), "only the disk claim remains")

        let drained = expectation(description: "quit stop is bounded")
        let started = ContinuousClock.now
        XCTAssertTrue(rt.stop(force: true) { drained.fulfill() })
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        XCTAssertTrue(MediaOccupancy.shared.occupies(store.paths.accountDir(id)), "teardown never drops the claim")

        // A late stop during quit may not commit, roll back or touch the journal.
        settle(machine)
        XCTAssertTrue(store.transactionPending(id))
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), Data("modified".utf8))

        // The next launch replays it.
        let fresh = AccountStore(paths: store.paths, secrets: FileSecretStore(root: store.paths.root))
        _ = fresh.recoverInterruptedTransactions()
        XCTAssertFalse(fresh.transactionPending(id))
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), original)
    }

    func testWedgedOrdinaryVMForceStopKeepsPermitAndClaimUntilQuit() throws {
        let store = try fixture(), rt = try runtime(store), machine = UnstoppedMachine()
        defer { settle(machine) }
        rt.setVMStateForTesting(.running)
        rt.hardStopRetryLimitForTesting = .milliseconds(150)
        rt.hardStopRetryIntervalForTesting = 0.02
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(machine),
            state: { machine.stopped ? .stopped : .running },
            canStop: { false },
            stop: { _ in }
        )
        let permit = try XCTUnwrap(rt.beginOperation(.reset))

        let wedged = expectation(description: "wedged")
        XCTAssertTrue(rt.stop(immediate: true, owner: permit) { wedged.fulfill() })
        wait(for: [wedged], timeout: 3)
        XCTAssertTrue(rt.stopWedged)
        XCTAssertTrue(MediaOccupancy.shared.occupies(store.paths.disk(id)))
        XCTAssertThrowsError(try store.recoverAccount(id, owner: permit))

        XCTAssertFalse(rt.stop(force: true), "force stop outside quit is refused while unstopped")
        XCTAssertEqual(rt.operation, permit, "the permit is not released early")
        XCTAssertEqual(store.state(of: id, owner: permit), .operating(permit))

        store.closeAccountWrites()
        rt.closeAdmission()
        XCTAssertNil(rt.operation)
        let quit = expectation(description: "quit")
        XCTAssertTrue(rt.stop(force: true) { quit.fulfill() })
        wait(for: [quit], timeout: 1)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertTrue(MediaOccupancy.shared.occupies(store.paths.disk(id)), "the unstopped VM stays claimed")
    }

    func testConfirmedStopAfterWedgeReleasesClaimOutsideQuit() throws {
        let store = try fixture(), rt = try runtime(store), machine = UnstoppedMachine()
        defer { settle(machine) }
        rt.setVMStateForTesting(.running)
        rt.hardStopRetryLimitForTesting = .milliseconds(150)
        rt.hardStopRetryIntervalForTesting = 0.02
        var completion: (@Sendable (Error?) -> Void)?
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(machine),
            state: { machine.stopped ? .stopped : .running },
            canStop: { completion == nil },
            stop: { completion = $0 }
        )
        let wedged = expectation(description: "wedged")
        XCTAssertTrue(rt.stop(immediate: true) { wedged.fulfill() })
        wait(for: [wedged], timeout: 3)
        XCTAssertTrue(rt.stopWedged)
        XCTAssertNotNil(rt.lifecycleRefusal)

        machine.stopped = true
        completion?(nil)
        let released = expectation(description: "released")
        DispatchQueue.main.async { released.fulfill() }
        wait(for: [released], timeout: 1)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertFalse(MediaOccupancy.shared.occupies(store.paths.disk(id)))
        XCTAssertNil(rt.lifecycleRefusal)
    }

    func testOccupancyJoinsOneClaimPerInstanceAndMatchesNestedPaths() {
        let machine = UnstoppedMachine()
        defer { settle(machine) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("occupancy-\(UUID().uuidString)")
        let first = MediaOccupancy.shared.hold(instance: ObjectIdentifier(machine), media: [root], permit: nil,
                                               retaining: [machine], isTerminal: { machine.stopped })
        let second = MediaOccupancy.shared.hold(instance: ObjectIdentifier(machine),
                                                media: [root.appendingPathComponent("other")], permit: nil,
                                                retaining: [machine], isTerminal: { true })
        XCTAssertTrue(first === second)
        XCTAssertTrue(MediaOccupancy.shared.occupies(root.appendingPathComponent("work/disk.raw")))
        XCTAssertTrue(MediaOccupancy.shared.occupies(root.deletingLastPathComponent()))
        XCTAssertFalse(MediaOccupancy.shared.occupies(URL(fileURLWithPath: root.path + "-sibling")))
        var fired = 0
        MediaOccupancy.shared.whenReleased(root) { fired += 1 }
        MediaOccupancy.shared.refresh()
        XCTAssertEqual(fired, 0)
        settle(machine)
        MediaOccupancy.shared.refresh()
        XCTAssertEqual(fired, 1)
        XCTAssertFalse(MediaOccupancy.shared.occupies(root))
    }
}

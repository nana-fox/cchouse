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

    // MARK: #545 deferred ACPI

    final class StopLog {
        var requests = 0
        var hardStops = 0
        var requestedAt: DispatchTime?
        var hardStoppedAt: DispatchTime?
    }

    private func acpiRuntime(guiReady: Bool) throws -> (AccountRuntime, StopLog) {
        let rt = try runtime(try fixture())
        let machine = UnstoppedMachine()
        let log = StopLog()
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(machine),
            state: { machine.stopped ? .stopped : .running },
            canStop: { true },
            stop: { completion in
                log.hardStops += 1
                log.hardStoppedAt = .now()
                machine.stopped = true
                completion(nil)
            },
            requestStop: {
                log.requests += 1
                log.requestedAt = .now()
            }
        )
        rt.setVMStateForTesting(.running)
        rt.guiReady = guiReady
        rt.stopGraceForTesting = 1
        rt.acpiDelayForTesting = 0.2
        return (rt, log)
    }

    private func pump(_ seconds: TimeInterval) {
        let done = expectation(description: "pump")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.fulfill() }
        wait(for: [done], timeout: seconds + 2)
    }

    func testACPIDeferredAfterNetworkRevokedWhenGUIReady() throws {
        let (rt, log) = try acpiRuntime(guiReady: true)
        let stopped = expectation(description: "stopped")
        let generation = rt.netGate.open()
        XCTAssertTrue(rt.netGate.acceptsTraffic)
        let begun = DispatchTime.now()
        XCTAssertTrue(rt.stop { stopped.fulfill() })
        XCTAssertEqual(rt.vmState, .stopping)
        XCTAssertThrowsError(try rt.netGate.admit(generation))
        XCTAssertFalse(rt.netGate.acceptsTraffic)
        XCTAssertEqual(log.requests, 0, "ACPI waits for the browser's batched write")
        pump(0.4)
        XCTAssertEqual(log.requests, 1)
        wait(for: [stopped], timeout: 3)
        XCTAssertEqual(log.hardStops, 1, "the grace deadline still hard-stops")
        // Compare recorded times: a stalled main thread may run both timers before `pump` returns.
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(log.requestedAt), begun + 0.2)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(log.hardStoppedAt), begun + 1)
        XCTAssertEqual(rt.vmState, .stopped)
    }

    func testPoweroffWaitsOnlyForCurrentGuestAndOnlyOnce() throws {
        enum Peer: CaseIterable { case legacy, stale, timeout, failure, disconnect, success, forced }
        for peer in Peer.allCases {
            let supported = peer != .legacy && peer != .stale
            let (rt, log) = try acpiRuntime(guiReady: true)
            var sockets: [Int32] = [-1, -1]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets), 0)
            defer { rt.guest.close(); close(sockets[0]); close(sockets[1]) }
            rt.guest.adopt(writer: SerialFDWriter(fd: sockets[0], generation: 2))
            rt.browserPoweroffGeneration = supported ? 2 : (peer == .stale ? 1 : nil)
            // The browser's window ends at 0.7 s; keep the hard deadline clear of it on a slow machine.
            if peer == .timeout { rt.stopGraceForTesting = 2 }
            let stopped = expectation(description: "hard deadline")
            let begun = DispatchTime.now()
            XCTAssertTrue(rt.stop { stopped.fulfill() })
            // The main queue has not run since `stop`, so no deferred request can hide here.
            XCTAssertEqual(log.requests, 0)
            if supported {
                // Main stays blocked: the flush must not wait for the ordinary ACPI delay.
                var ready = pollfd(fd: sockets[1], events: Int16(POLLIN), revents: 0)
                XCTAssertEqual(poll(&ready, 1, 2000), 1)
                var bytes = [UInt8](repeating: 0, count: 4096)
                let count = recv(sockets[1], &bytes, bytes.count, MSG_DONTWAIT)
                let request = try XCTUnwrap(String(decoding: bytes.prefix(max(0, count)), as: UTF8.self)
                    .split(separator: "\n").first { $0.contains("chromium_prepare_poweroff") })
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any])
                let id = try XCTUnwrap(body["id"] as? String)
                let success = Data(#"{"id":"\#(id)","ok":true}"#.utf8)
                switch peer {
                case .timeout: pump(0.82)
                case .failure: rt.guest.handle(Data(#"{"id":"\#(id)","ok":false,"error":"busy"}"#.utf8))
                case .disconnect: rt.guest.dropConnection()
                case .success: rt.guest.handle(success)
                case .forced: XCTAssertTrue(rt.stop(immediate: true))
                case .legacy, .stale: XCTFail("unexpected capability")
                }
                if peer != .timeout { pump(0.25) }
                rt.guest.handle(success)
            } else {
                pump(0.25)
            }
            XCTAssertEqual(log.requests, peer == .forced ? 0 : 1)
            // An early answer never beats the ordinary delay; silence holds the request until 0.7 s.
            if peer != .forced {
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(log.requestedAt), begun + (peer == .timeout ? 0.7 : 0.2), "\(peer)")
            }
            wait(for: [stopped], timeout: 3)
            XCTAssertEqual(log.hardStops, 1)
        }
    }

    func testACPIImmediateWhenGUINotReady() throws {
        let (rt, log) = try acpiRuntime(guiReady: false)
        let stopped = expectation(description: "stopped")
        XCTAssertTrue(rt.stop { stopped.fulfill() })
        XCTAssertEqual(log.requests, 1)
        wait(for: [stopped], timeout: 3)
    }

    func testHardStopSuppressesLateACPI() throws {
        let (rt, log) = try acpiRuntime(guiReady: true)
        let stopped = expectation(description: "stopped")
        XCTAssertTrue(rt.stop { stopped.fulfill() })
        XCTAssertTrue(rt.stop(immediate: true))
        wait(for: [stopped], timeout: 3)
        XCTAssertEqual(log.hardStops, 1)
        pump(0.4)
        XCTAssertEqual(log.requests, 0, "a deferred ACPI never follows a hard stop or teardown")
    }

    func testDeferredACPIIsDiscardedAfterTargetReplacement() throws {
        let (rt, log) = try acpiRuntime(guiReady: true)
        XCTAssertTrue(rt.stop())
        let replacement = UnstoppedMachine()
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(replacement),
            state: { replacement.stopped ? .stopped : .running },
            canStop: { true },
            stop: { _ in XCTFail("stale deadline reached the replacement") },
            requestStop: { XCTFail("stale ACPI reached the replacement") }
        )
        pump(0.4)
        XCTAssertEqual(log.requests, 0)
        XCTAssertEqual(log.hardStops, 0)
        rt.stopTargetForTesting = nil
        rt.setVMStateForTesting(.stopped)
    }

    func testGraceTimeoutPreemptsDeferredACPI() throws {
        let (rt, log) = try acpiRuntime(guiReady: true)
        rt.stopGraceForTesting = 0.05
        let stopped = expectation(description: "hard stop")
        XCTAssertTrue(rt.stop { stopped.fulfill() })
        wait(for: [stopped], timeout: 1)
        pump(0.3)
        XCTAssertEqual(log.requests, 0)
        XCTAssertEqual(log.hardStops, 1)
    }

    func testImmediateStopNeverRequestsACPI() throws {
        let (rt, log) = try acpiRuntime(guiReady: true)
        let stopped = expectation(description: "stopped")
        XCTAssertTrue(rt.stop(immediate: true) { stopped.fulfill() })
        wait(for: [stopped], timeout: 3)
        pump(0.4)
        XCTAssertEqual(log.requests, 0)
        XCTAssertEqual(log.hardStops, 1)
    }

    private func waitUntil(_ timeout: Duration = .seconds(4), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    private func wedgeTarget(_ rt: AccountRuntime, _ machine: UnstoppedMachine) {
        rt.setVMStateForTesting(.running)
        rt.stopGraceForTesting = 0.02
        rt.hardStopRetryLimitForTesting = .milliseconds(150)
        rt.hardStopRetryIntervalForTesting = 0.02
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(machine),
            state: { machine.stopped ? .stopped : .running },
            canStop: { false },
            stop: { _ in }
        )
    }

    /// Real `runStoppedOperation`: the failure reaches the caller once, but the permit stays with the
    /// unstopped VM, plugin edits cannot take the account, and the poll alone settles everything.
    func testRunStoppedOperationWedgeKeepsPermitRefusesPluginEditAndPollSettlesOnce() async throws {
        let store = try fixture(), rt = try runtime(store), machine = UnstoppedMachine()
        defer { settle(machine) }
        wedgeTarget(rt, machine)
        var failures: [String] = []
        XCTAssertTrue(rt.runStoppedOperation(.reset, onFailure: { failures.append(String(describing: $0)) }) { _ in
            XCTFail("reset ran against an unstopped disk")
        })
        let permit = try XCTUnwrap(rt.operation)
        let failed = await waitUntil { !failures.isEmpty }
        XCTAssertTrue(failed)
        XCTAssertEqual(failures, ["环境尚未停止，磁盘未更改"])
        XCTAssertTrue(rt.stopWedged)
        XCTAssertEqual(rt.workspaceToolbarStatus, "关机未完成")
        // The held permit protects the disk. It must not read as a reset still in progress.
        XCTAssertTrue(rt.isResetting)
        XCTAssertNil(rt.workspaceBootOverlay(for: .overview))
        XCTAssertNil(rt.workspaceBootOverlay(for: .browser))
        let menu = MoreMenuSpec.derive(power: rt.powerControl, operationStatus: rt.operationStatus,
                                       cliInstalled: false, showsDefaultControls: false, isDefault: false)
        XCTAssertEqual(menu.entries.first, .status("环境未能停止，请重启 cchouse"))
        XCTAssertEqual(WorkspaceBanner.pick(for: rt), .error("环境未能停止，请重启 cchouse"))

        XCTAssertEqual(rt.operation, permit, "the failure callback no longer releases the permit")
        XCTAssertEqual(store.state(of: id), .operating(permit))
        XCTAssertNil(rt.beginPluginEdit("demo"), "plugin requests cannot re-acquire the account")
        XCTAssertNil(store.reserve(.configurePlugin, for: id))
        XCTAssertFalse(rt.runStoppedOperation(.delete, onFailure: { _ in XCTFail("second failure") }) { _ in
            XCTFail("delete ran against an unstopped disk")
        })

        // No delegate and no stop callback: only the occupancy poll sees the terminal state.
        machine.stopped = true
        let settled = await waitUntil { rt.vmState == .stopped }
        XCTAssertTrue(settled, "poll-only terminal detection must close `stopping`")
        XCTAssertNil(rt.operation)
        XCTAssertEqual(store.state(of: id), .idle)
        XCTAssertFalse(rt.stopWedged)
        XCTAssertNil(rt.lifecycleRefusal)
        XCTAssertEqual(failures.count, 1, "settled once")
        XCTAssertEqual(rt.workspaceToolbarStatus, "已关机")
        XCTAssertEqual(rt.powerControl.accessibilityValue, "已关机")
        XCTAssertNil(WorkspaceBanner.pick(for: rt), "a confirmed stop needs no restart")
        rt.lastError = "其他错误"
        XCTAssertEqual(WorkspaceBanner.pick(for: rt), .error("其他错误"))
    }

    func testForceStopWhileStoppingKeepsPermitUntilConfirmedStop() throws {
        let store = try fixture(), rt = try runtime(store), machine = UnstoppedMachine()
        defer { settle(machine) }
        wedgeTarget(rt, machine)
        rt.stopGraceForTesting = 60
        let permit = try XCTUnwrap(rt.beginOperation(.reset))
        XCTAssertTrue(rt.stop(owner: permit))
        XCTAssertEqual(rt.vmState, .stopping)

        XCTAssertTrue(rt.stop(force: true))
        XCTAssertEqual(rt.operation, permit, "a forced stop before the timeout keeps the permit")
        XCTAssertEqual(store.state(of: id), .operating(permit))
        XCTAssertNil(rt.beginPluginEdit("demo"))

        machine.stopped = true
        XCTAssertTrue(rt.stop(force: true, immediate: true))
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertNil(rt.operation)
        XCTAssertEqual(store.state(of: id), .idle)
    }

    /// The export path: `stopForBackup` returns at the wedge and the coordinator hands the permit back.
    func testUnstoppedBackupExportHoldsPermitUntilLateStopThenSettles() async throws {
        let store = try fixture(), rt = try runtime(store), machine = UnstoppedMachine()
        defer { settle(machine) }
        wedgeTarget(rt, machine)
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        await rt.stopForBackup(owner: permit)
        XCTAssertTrue(rt.stopWedged)
        rt.finishOperation(permit)
        XCTAssertEqual(rt.operation, permit)
        XCTAssertEqual(store.state(of: id), .operating(permit))

        settle(machine)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertNil(rt.operation)
        XCTAssertEqual(store.state(of: id), .idle)
        XCTAssertNil(rt.lifecycleRefusal)
    }

    /// A desktop-app revocation failure force-stops the VM while a plugin edit awaits its proof: the
    /// edit ends logically, but its store reservation blocks re-entry until VZ confirms the stop.
    func testForcedStopDuringPluginEditKeepsReservationUntilConfirmedStop() async throws {
        let store = try fixture(), rt = try runtime(store), machine = UnstoppedMachine()
        defer { settle(machine) }
        wedgeTarget(rt, machine)
        let permit = try XCTUnwrap(rt.beginPluginEdit("demo"))
        XCTAssertTrue(rt.ownsPluginStopPermit(permit))

        XCTAssertTrue(rt.stop(force: true))
        XCTAssertEqual(rt.vmState, .stopping)
        XCTAssertNil(rt.pluginBeingEdited, "the edit is cancelled at once")
        XCTAssertFalse(rt.ownsPluginStopPermit(permit), "a pending proof can no longer succeed")
        rt.finishPluginEdit(permit)
        XCTAssertNil(rt.beginPluginEdit("demo"), "no re-entry while stopping, before any wedge claim")
        XCTAssertNil(store.reserve(.configurePlugin, for: id))
        XCTAssertNil(rt.beginOperation(.reset))

        let wedged = await waitUntil { rt.stopWedged }
        XCTAssertTrue(wedged)
        XCTAssertEqual(MediaOccupancy.shared.owners(of: store.paths.accountDir(id)), [permit])
        XCTAssertNil(rt.beginPluginEdit("demo"), "no re-entry while wedged")
        XCTAssertNil(store.reserve(.configurePlugin, for: id))

        settle(machine)
        XCTAssertEqual(rt.vmState, .stopped)
        let next = try XCTUnwrap(rt.beginPluginEdit("demo"), "a confirmed stop hands the reservation back")
        rt.finishPluginEdit(next)
        XCTAssertEqual(store.state(of: id), .idle)
    }

    func testPluginEditRefusedWhileOrdinaryStopIsPending() throws {
        let store = try fixture(), rt = try runtime(store), machine = UnstoppedMachine()
        defer { settle(machine) }
        wedgeTarget(rt, machine)
        rt.stopGraceForTesting = 60
        XCTAssertTrue(rt.stop())
        XCTAssertEqual(rt.vmState, .stopping)
        XCTAssertNil(rt.beginPluginEdit("demo"))
        XCTAssertEqual(store.state(of: id), .idle)
    }

    /// A start awaiting guestd fails once when a concurrent stop wedges; the late stop adds nothing.
    func testWedgeFailsPendingStartOnceAndLateStopDoesNotCallAgain() async throws {
        let store = try fixture(), rt = try runtime(store), machine = UnstoppedMachine()
        defer { settle(machine) }
        var results: [String] = []
        _ = rt.beginStartAttempt(mode: .offline, bootLabel: nil) { result in
            switch result {
            case .success: results.append("ok")
            case .failure(let error): results.append(String(describing: error))
            }
        }
        wedgeTarget(rt, machine)
        XCTAssertEqual(rt.pendingStartCount, 1)

        XCTAssertTrue(rt.stop(immediate: true))
        let wedged = await waitUntil { rt.stopWedged }
        XCTAssertTrue(wedged)
        XCTAssertEqual(results, ["环境未能停止，请重启 cchouse"])
        XCTAssertEqual(rt.pendingStartCount, 0)

        settle(machine)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertEqual(results.count, 1, "the late terminal state does not call the start back again")
    }

    /// Quit arrives while an owned stop is pending: permits are revoked at once, yet the claim made at
    /// the later timeout still names the original owner.
    func testQuitBeforeStopTimeoutKeepsOwnerIdentityOnClaim() async throws {
        let store = try fixture(), rt = try runtime(store), machine = UnstoppedMachine()
        defer { settle(machine) }
        wedgeTarget(rt, machine)
        rt.stopGraceForTesting = 0.2
        let permit = try XCTUnwrap(rt.beginOperation(.reset))
        XCTAssertTrue(rt.stop(owner: permit))
        XCTAssertEqual(rt.vmState, .stopping)

        store.closeAccountWrites()
        rt.closeAdmission()
        XCTAssertNil(rt.operation, "quit closes writes immediately")
        XCTAssertFalse(store.accountWritesOpen)

        let claimed = await waitUntil { MediaOccupancy.shared.occupies(store.paths.accountDir(id)) }
        XCTAssertTrue(claimed)
        XCTAssertEqual(MediaOccupancy.shared.owners(of: store.paths.accountDir(id)), [permit])
        XCTAssertNil(rt.operation)
        XCTAssertEqual(rt.vmState, .stopped, "quit tears down without waiting for VZ")
    }

    /// Between `ProvisioningVM` claiming the maintenance VM and `runOffline` throwing, nothing joins.
    func testSecondStartCannotJoinUpgradeOnceItsVMIsClaimed() async throws {
        let store = try fixture(), rt = try runtime(store), machine = UnstoppedMachine()
        defer { settle(machine) }
        final class Gate: @unchecked Sendable { var claimed = false; var open = false }
        let gate = Gate()
        let accountDir = store.paths.accountDir(id)
        rt.runUpgradeForTesting = { _ in
            await MainActor.run {
                _ = MediaOccupancy.shared.hold(instance: ObjectIdentifier(machine), media: [accountDir], permit: nil,
                                               retaining: [machine], isTerminal: { machine.stopped })
                gate.claimed = true
            }
            // Stands in for draining the serial console after the claim.
            while !gate.open { try await Task.sleep(for: .milliseconds(10)) }
            throw ProvisioningError.stopUnconfirmed
        }
        var first: [String] = []
        rt.start { if case .failure(let error) = $0 { first.append(String(describing: error)) } }
        let claimed = await waitUntil { gate.claimed }
        XCTAssertTrue(claimed)
        XCTAssertTrue(rt.isUpgrading)
        XCTAssertFalse(rt.canJoinUpgrade)

        var second: [String] = []
        rt.start { if case .failure(let error) = $0 { second.append(String(describing: error)) } }
        XCTAssertEqual(second, ["环境未能停止，请重启 cchouse"], "refused at once, not queued on the upgrade")

        gate.open = true
        let done = await waitUntil { !first.isEmpty }
        XCTAssertTrue(done)
        XCTAssertEqual(first, ["环境未能停止，请重启 cchouse"])
        XCTAssertEqual(second.count, 1)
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

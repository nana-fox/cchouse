import AppKit
import CCHCore
import Darwin
import Foundation
import Virtualization
import XCTest
import os
@testable import CCHouseKit

/// #410: lifecycle reliability (M-03 probe cancellation & quit cleanup, M-06 continuation/Task
/// cancellation safety, M-07 bounded VM stop & ⌘Q watchdog).
@MainActor
final class LifecycleWatchdogTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("accounts"), withIntermediateDirectories: true)
        try Data("3\n".utf8).write(to: root.appendingPathComponent("layout-version"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeScript(_ name: String, body: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(url.path, 0o755), 0)
        return url
    }

    private func makeStore() throws -> (AccountStore, AccountID) {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID("cc01"))
        let cfg = AccountConfig(id: id, displayName: "测试账号", macAddress: "02:00:00:00:00:01",
                                cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "")
        try store.save(cfg)
        return (store, id)
    }

    private func waitForPIDFile(_ url: URL, timeout: TimeInterval = 3) -> pid_t? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let pid = pid_t(text), pid > 0 {
                return pid
            }
            usleep(10_000)
        }
        return nil
    }

    private func waitForProcessExit(_ pid: pid_t, timeout: TimeInterval = 3) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while kill(pid, 0) == 0 && Date() < deadline { usleep(10_000) }
        return kill(pid, 0) != 0
    }

    // MARK: - M-03: ProxyProbe cancellation, netQueue decoupling & quit cleanup

    func testProxyProbeCancellationTerminatesHelperAndEscalatesToSIGKILL() throws {
        // Pre-cancelled handle fails immediately without launching the helper.
        let preCancelled = ProxyProbe.Cancellation(sigkillGrace: 0.1)
        preCancelled.cancel()
        let marker = root.appendingPathComponent("should-not-run")
        let shouldNotRun = try makeScript("no-run", body: """
        #!/bin/sh
        : > '\(marker.path)'
        """)
        XCTAssertThrowsError(try ProxyProbe.runHelper(shouldNotRun, args: [], stdin: Data(), timeout: 5,
                                                      sigkillGrace: 0.1, cancellation: preCancelled)) { error in
            XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        // Active helper ignoring SIGTERM must be killed via SIGKILL escalation on cancel().
        let pidFile = root.appendingPathComponent("cancel-helper.pid")
        let stubbornHelper = try makeScript("stubborn-helper", body: """
        #!/bin/sh
        trap '' TERM
        echo $$ > '\(pidFile.path)'
        exec /bin/sleep 30
        """)
        let cancelToken = ProxyProbe.Cancellation(sigkillGrace: 0.15)
        let started = ContinuousClock.now
        let finished = expectation(description: "cancelled runHelper returns")
        var caughtError: Error?

        DispatchQueue.global().async {
            do {
                _ = try ProxyProbe.runHelper(stubbornHelper, args: [], stdin: Data(), timeout: 15,
                                             sigkillGrace: 0.15, cancellation: cancelToken)
            } catch {
                caughtError = error
            }
            finished.fulfill()
        }

        let pid = try XCTUnwrap(waitForPIDFile(pidFile), "helper did not start")
        defer { if kill(pid, 0) == 0 { kill(pid, SIGKILL) } }
        cancelToken.cancel()

        wait(for: [finished], timeout: 3)
        XCTAssertTrue(caughtError is CancellationError, "expected CancellationError, got \(String(describing: caughtError))")
        XCTAssertTrue(waitForProcessExit(pid, timeout: 2), "stubborn helper survived SIGKILL escalation")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
    }

    func testProxyProbeTimeoutEscalatesToSIGKILL() throws {
        let pidFile = root.appendingPathComponent("timeout-helper.pid")
        let stubbornHelper = try makeScript("timeout-helper", body: """
        #!/bin/sh
        trap '' TERM
        echo $$ > '\(pidFile.path)'
        exec /bin/sleep 30
        """)
        let started = ContinuousClock.now
        XCTAssertThrowsError(try ProxyProbe.runHelper(stubbornHelper, args: [], stdin: Data(),
                                                      timeout: 0.2, sigkillGrace: 0.15)) { error in
            XCTAssertEqual(error as? ProxyProbe.ProbeError, .timeout)
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
        if let pid = waitForPIDFile(pidFile, timeout: 0.1) {
            XCTAssertTrue(waitForProcessExit(pid, timeout: 2))
        }
    }

    func testAccountRuntimeRecheckDecoupledFromNetQueueAndCancelledOnGenerationChange() throws {
        let (store, id) = try makeStore()
        let gate = NetGate()
        gate.open()
        let rt = AccountRuntime(config: try store.load(id), store: store, netGate: gate)
        rt.setVMStateForTesting(.running)
        rt.setUpstreamForTesting(UpstreamEndpoint(ipv4: "127.0.0.1", port: 1080))
        rt.probeSigkillGraceForTesting = 0.15

        let pidFile = root.appendingPathComponent("recheck-helper.pid")
        let hungHelper = try makeScript("hung-nethelper", body: """
        #!/bin/sh
        trap '' TERM
        echo $$ > '\(pidFile.path)'
        exec /bin/sleep 30
        """)
        rt.probeHelperOverrideForTesting = hungHelper

        let recheckDone = expectation(description: "recheck cancelled")
        var recheckMessage: String?
        rt.recheck(trigger: .manual) { msg in
            recheckMessage = msg
            recheckDone.fulfill()
        }

        let pid = try XCTUnwrap(waitForPIDFile(pidFile), "recheck helper did not start")
        defer { if kill(pid, 0) == 0 { kill(pid, SIGKILL) } }

        // netQueue must stay unblocked while the probe helper is running.
        let netQueuePing = expectation(description: "netQueue runs while probe is active")
        rt.runOnNetQueueForTesting { netQueuePing.fulfill() }
        wait(for: [netQueuePing], timeout: 1)

        // Advancing NetGate (generation change) immediately kills the in-flight probe helper.
        _ = gate.advance()
        wait(for: [recheckDone], timeout: 3)
        XCTAssertEqual(recheckMessage, "检测已取消")
        XCTAssertTrue(waitForProcessExit(pid, timeout: 2), "recheck helper survived NetGate generation change")
    }

    /// M-03: normal `stopAll` must kill tracked Xray children instead of leaving orphans alive.
    func testStopAllKillsTrackedXrayChildren() throws {
        let (store, _) = try makeStore()
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try p.run()
        let pid = p.processIdentifier
        XraySupervisor.track(pid)
        defer {
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
            p.waitUntilExit()
        }

        let done = expectation(description: "stopAll completes")
        model.stopAll { done.fulfill() }
        wait(for: [done], timeout: 3)

        XCTAssertTrue(waitForProcessExit(pid, timeout: 2), "tracked xray child survived normal stopAll")
        XCTAssertFalse(XraySupervisor.liveChildren.contains(pid))
    }

    // MARK: - M-06: Continuation & Task cancellation safety

    /// M-06: `closeAdmission()` during `runStoppedOperation(.restart)` must invoke `onFailure(CancellationError())`
    /// exactly once so `AppModel.openDesktop`'s `CheckedContinuation` never leaks.
    func testRunStoppedOperationInvokesOnFailureOnceOnCloseAdmission() throws {
        let (store, id) = try makeStore()
        let rt = AccountRuntime(config: try store.load(id), store: store)
        var savedStopAck: (() -> Void)?
        var failures: [Error] = []
        var performed = 0

        let accepted = rt.runStoppedOperation(.restart, requestStop: { ack in
            savedStopAck = ack
        }, onFailure: { error in
            failures.append(error)
        }) { _ in
            performed += 1
        }
        XCTAssertTrue(accepted)
        XCTAssertNotNil(savedStopAck)

        // Simulate App quit / closeAdmission while the VM stop is still in flight.
        rt.closeAdmission()
        // Even if the stale stop ack later arrives, neither perform nor a duplicate onFailure may run.
        savedStopAck?()

        XCTAssertEqual(performed, 0)
        XCTAssertEqual(failures.count, 1, "closeAdmission must fire onFailure exactly once to avoid continuation leak")
        XCTAssertTrue(failures.first is CancellationError, "expected CancellationError, got \(String(describing: failures.first))")
    }

    /// M-06: async continuation awaiting `runStoppedOperation(.restart)` resumes cleanly when
    /// `closeAdmission()` cancels the operation.
    func testContinuationAwaitingRunStoppedOperationDoesNotLeakOnCloseAdmission() async throws {
        let (store, id) = try makeStore()
        let rt = AccountRuntime(config: try store.load(id), store: store)

        let task = Task { @MainActor in
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                var resumed = false
                func finish(_ result: Result<Void, Error>) {
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(with: result)
                }
                let accepted = rt.runStoppedOperation(.restart, requestStop: { _ in
                    // Hold stop ack until closeAdmission fires.
                }, onFailure: { error in
                    finish(.failure(error))
                }) { _ in
                    finish(.success(()))
                }
                if !accepted { finish(.failure(DesktopAppError.busy)) }
            }
        }

        try await Task.sleep(for: .milliseconds(30))
        rt.closeAdmission()

        do {
            try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
    }

    /// M-06: cancelling a Task awaiting `GuestChannel.sendAsync` must resume promptly with
    /// `CancellationError` instead of waiting out the full request timeout.
    func testGuestChannelSendAsyncCancelsPromptly() async throws {
        var sv: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        defer { close(sv[0]); close(sv[1]) }
        let guest = GuestChannel(writer: SerialFDWriter(fd: sv[0], generation: 1))
        defer { guest.close() }

        let started = ContinuousClock.now
        let task = Task {
            try await guest.sendAsync(.ping, timeout: 10)
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    func testGuestChannelDesktopCancelsPromptly() async throws {
        var sv: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        defer { close(sv[0]); close(sv[1]) }
        let guest = GuestChannel(writer: SerialFDWriter(fd: sv[0], generation: 1))
        defer { guest.close() }

        let started = ContinuousClock.now
        let task = Task {
            try await guest.desktop(
                .hello(boot: String(repeating: "a", count: 32), client: String(repeating: "b", count: 32), events: []),
                timeout: 10
            )
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    func testEnsureRunningForBackupCancelsPromptlyOnTaskCancel() async throws {
        let (store, id) = try makeStore()
        let rt = AccountRuntime(config: try store.load(id), store: store)
        rt.onStartVMForTesting = { _, _, _ in
            // Hold completion indefinitely to simulate a long VM boot.
            true
        }
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        defer { rt.finishOperation(permit) }

        let started = ContinuousClock.now
        let task = Task {
            try await rt.ensureRunningForBackup(owner: permit, bootNetworkOverride: nil, bootText: nil)
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()

        do {
            try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    // MARK: - M-07: Bounded VM stop & ⌘Q watchdog

    func testStopImmediatePenetratesStoppingState() throws {
        let (store, id) = try makeStore()
        let rt = AccountRuntime(config: try store.load(id), store: store)
        rt.setVMStateForTesting(.running)
        rt.stopGraceForTesting = 12 // ordinary graceful stop would wait 12s

        final class FakeMachine {
            var state: VZVirtualMachine.State = .running
            var stopCalls = 0
        }
        let fake = FakeMachine()
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(fake),
            state: { fake.state },
            canStop: { true },
            stop: { completion in
                fake.stopCalls += 1
                fake.state = .stopped
                completion(nil)
            }
        )

        let gracefulDone = expectation(description: "graceful stop waiter flushed")
        XCTAssertTrue(rt.stop(immediate: false) { gracefulDone.fulfill() })
        XCTAssertEqual(rt.vmState, .stopping)
        XCTAssertEqual(fake.stopCalls, 0, "graceful stop should wait before hard stop")

        // Immediate stop while already `.stopping` must invoke hard stop right away.
        let immediateDone = expectation(description: "immediate stop waiter flushed")
        let started = ContinuousClock.now
        XCTAssertTrue(rt.stop(immediate: true) { immediateDone.fulfill() })

        wait(for: [gracefulDone, immediateDone], timeout: 2)
        XCTAssertEqual(fake.stopCalls, 1)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    func testRecheckCompletionDoesNotSelfCancelValidResult() throws {
        let (store, id) = try makeStore()
        let gate = NetGate()
        gate.open()
        let rt = AccountRuntime(config: try store.load(id), store: store, netGate: gate)
        rt.setVMStateForTesting(.running)
        rt.setUpstreamForTesting(UpstreamEndpoint(ipv4: "127.0.0.1", port: 1080))

        let okHelper = try makeScript("ok-nethelper", body: """
        #!/bin/sh
        cat >/dev/null
        printf '{"ip":"198.51.100.10","location":"Tokyo","isp":"Example","latency_ms":12}\\n'
        """)
        rt.probeHelperOverrideForTesting = okHelper

        let done = expectation(description: "recheck succeeds without self-cancelling")
        var message: String? = "not-called"
        rt.recheck(trigger: .manual) { msg in
            message = msg
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
        XCTAssertNil(message)
        XCTAssertEqual(rt.liveProbe?.ip, "198.51.100.10")
        XCTAssertFalse(rt.checking)
    }

    func testStopImmediateDoesNotBypassWaitForStart() throws {
        let (store, id) = try makeStore()
        let rt = AccountRuntime(config: try store.load(id), store: store)
        rt.setVMStateForTesting(.starting)

        final class StartingMachine {
            var stopCalls = 0
        }
        let machine = StartingMachine()
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(machine),
            state: { .starting },
            canStop: { true },
            stop: { completion in
                machine.stopCalls += 1
                completion(nil)
            }
        )

        XCTAssertTrue(rt.stop(immediate: false))
        XCTAssertEqual(rt.vmState, .stopping)
        // While waiting for VZ start callback (`.waitForStart`), immediate stop must not call `stop()`.
        XCTAssertTrue(rt.stop(immediate: true))
        XCTAssertEqual(machine.stopCalls, 0)
    }

    func testWedgedStopOutsideQuitBlocksLifecycleWithoutMarkingStopped() throws {
        let (store, id) = try makeStore()
        let rt = AccountRuntime(config: try store.load(id), store: store)
        rt.setVMStateForTesting(.running)
        rt.hardStopRetryLimitForTesting = .milliseconds(600)
        rt.hardStopRetryIntervalForTesting = 0.02

        final class WedgedMachine {
            var canStopChecks = 0
        }
        let wedged = WedgedMachine()
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(wedged),
            state: { .running },
            canStop: {
                wedged.canStopChecks += 1
                return false
            },
            stop: { _ in XCTFail("stop should not be called when canStop is false") }
        )

        let done = expectation(description: "wedged stop notifies waiter and blocks lifecycle")
        let started = ContinuousClock.now
        XCTAssertTrue(rt.stop(immediate: true) { done.fulfill() })

        wait(for: [done], timeout: 5)
        XCTAssertTrue(rt.stopWedged, "wedged VM outside quit must set stopWedged")
        XCTAssertNil(rt.powerControl.transition, "the power switch must not keep spinning")
        XCTAssertEqual(rt.powerControl.accessibilityValue, "关机未完成")
        XCTAssertEqual(rt.powerControl.toggleRefusal, "环境未能停止，请重启 cchouse")
        rt.lastError = nil // The banner can be closed; these must not.
        XCTAssertEqual(rt.workspaceToolbarStatus, "关机未完成")
        XCTAssertEqual(rt.accountStatus.menuText, "关机未完成")
        XCTAssertEqual(rt.workspaceSidebarStatus, "关机未完成，请重启 cchouse")
        XCTAssertEqual(rt.vmState, .stopping, "wedged VM outside quit must NOT be marked .stopped")
        XCTAssertEqual(rt.lifecycleRefusal, "环境未能停止，请重启 cchouse")
        XCTAssertNil(rt.beginOperation(.reset), "reset must be refused while VM is wedged")
        XCTAssertNil(rt.beginOperation(.delete), "delete must be refused while VM is wedged")
        XCTAssertGreaterThanOrEqual(wedged.canStopChecks, 2)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))

        // Calling stop() again while wedged outside quit must NOT hang on stopWaiters;
        // it must return false without invoking completion (matching every other `return false` path).
        var secondCompletionCalled = false
        let secondAccepted = rt.stop { secondCompletionCalled = true }
        XCTAssertFalse(secondAccepted, "second stop while wedged outside quit must be rejected")
        XCTAssertFalse(secondCompletionCalled, "rejected stop must not invoke completion")
        XCTAssertTrue(rt.stopWedged)
        XCTAssertEqual(rt.vmState, .stopping)

        // When App later quits (`closeAdmission`), forced stop tears down cleanly.
        let quitDone = expectation(description: "quit drains wedged stop")
        rt.closeAdmission()
        XCTAssertTrue(rt.stop(force: true) { quitDone.fulfill() })
        wait(for: [quitDone], timeout: 1)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertFalse(rt.stopWedged)
    }

    func testStopForBackupSecondCallWhileWedgedDoesNotHangOrDoubleResume() async throws {
        let (store, id) = try makeStore()
        let rt = AccountRuntime(config: try store.load(id), store: store)
        defer { rt.closeAdmission(); _ = rt.stop(force: true) }

        rt.setVMStateForTesting(.running)
        rt.stopGraceForTesting = 0.02
        rt.hardStopRetryLimitForTesting = .milliseconds(80)
        rt.hardStopRetryIntervalForTesting = 0.02

        final class WedgedMachine {}
        let wedged = WedgedMachine()
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(wedged),
            state: { .running },
            canStop: { false },
            stop: { _ in }
        )

        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        defer { rt.finishOperation(permit) }

        // First stopForBackup triggers the wedged timeout and returns once stopWaiters drains.
        await rt.stopForBackup(owner: permit)
        XCTAssertTrue(rt.stopWedged)
        XCTAssertEqual(rt.vmState, .stopping)

        // Second stopForBackup with the same permit (e.g. cleanup after onCancel) must return
        // promptly without hanging or double-resuming its continuation.
        var returned = false
        let finished = expectation(description: "second stopForBackup returns immediately while wedged")
        let task = Task { @MainActor in
            await rt.stopForBackup(owner: permit)
            returned = true
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 1)
        if !returned {
            rt.closeAdmission()
            _ = rt.stop(force: true)
        }
        await task.value
        XCTAssertTrue(returned)
        XCTAssertTrue(rt.stopWedged)
        XCTAssertEqual(rt.vmState, .stopping)
    }

    func testWedgedStopDuringQuitForcesTeardown() throws {
        let (store, id) = try makeStore()
        let rt = AccountRuntime(config: try store.load(id), store: store)
        rt.setVMStateForTesting(.running)
        rt.hardStopRetryLimitForTesting = .milliseconds(150)
        rt.hardStopRetryIntervalForTesting = 0.03

        final class WedgedMachine {}
        let wedged = WedgedMachine()
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(wedged),
            state: { .running },
            canStop: { false },
            stop: { _ in XCTFail("stop should not be called when canStop is false") }
        )

        rt.closeAdmission()
        let done = expectation(description: "wedged stop during quit forces teardown")
        XCTAssertTrue(rt.stop(force: true, immediate: true) { done.fulfill() })
        wait(for: [done], timeout: 2)
        XCTAssertEqual(rt.vmState, .stopped)
    }

    func testHungStopCallbackConvergesAtHardStopDeadline() throws {
        let (store, id) = try makeStore()
        let rt = AccountRuntime(config: try store.load(id), store: store)
        rt.setVMStateForTesting(.running)
        rt.hardStopRetryLimitForTesting = .milliseconds(150)
        rt.hardStopRetryIntervalForTesting = 0.05

        final class HungCallbackMachine {
            var stopCalls = 0
        }
        let hung = HungCallbackMachine()
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(hung),
            state: { .running },
            canStop: { true },
            stop: { _ in
                hung.stopCalls += 1
                // Intentionally never invoke completion to simulate a wedged VZ stop callback.
            }
        )

        let done = expectation(description: "one-shot deadline converges hung stop callback")
        let started = ContinuousClock.now
        XCTAssertTrue(rt.stop(immediate: true) { done.fulfill() })
        wait(for: [done], timeout: 2)
        XCTAssertEqual(hung.stopCalls, 1)
        XCTAssertTrue(rt.stopWedged)
        XCTAssertEqual(rt.vmState, .stopping)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    func testProvisioningVMAwaitStopIsBoundedWhenWedgedOrHung() async {
        var stopCalls = 0
        let started = ContinuousClock.now
        let wedgedResult = await ProvisioningVM.awaitStop(
            limit: .milliseconds(800),
            pollInterval: .milliseconds(20),
            isTerminal: { false },
            canStop: { true },
            stop: { stopCalls += 1 }
        )
        XCTAssertFalse(wedgedResult)
        XCTAssertGreaterThanOrEqual(stopCalls, 2)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))

        // Hung stop() closure that never returns must still finish at the deadline.
        let hungStarted = ContinuousClock.now
        let hungResult = await ProvisioningVM.awaitStop(
            limit: .milliseconds(200),
            pollInterval: .milliseconds(25),
            isTerminal: { false },
            canStop: { true },
            stop: { try? await Task.sleep(for: .seconds(30)) }
        )
        XCTAssertFalse(hungResult)
        XCTAssertLessThan(ContinuousClock.now - hungStarted, .seconds(5))

        var attempts = 0
        let converged = await ProvisioningVM.awaitStop(
            limit: .seconds(5),
            pollInterval: .milliseconds(20),
            isTerminal: { attempts >= 2 },
            canStop: { true },
            stop: { attempts += 1 }
        )
        XCTAssertTrue(converged)
        XCTAssertEqual(attempts, 2)
    }

    func testQuitGraceCoversFullStopAndDrainBudget() {
        let minimumBudget = AccountRuntime.gracefulStopGrace
            + AccountRuntime.hardStopRetrySeconds
            + AccountRuntime.quitNetworkDrainLimit
        XCTAssertGreaterThan(AppDelegate.quitGrace, minimumBudget)
        XCTAssertEqual(AppDelegate.appQuitWatchdogGrace, AppDelegate.quitGrace)
    }

    func testAppDelegateQuitWatchdogFiresWhenStalledAndCancelsWhenDrained() throws {
        _ = NSApplication.shared

        // Case A: stopAll stalls → off-main quit watchdog fires after grace.
        let (storeA, _) = try makeStore()
        let modelA = try AppModel(paths: storeA.paths)
        defer { modelA.shutdownControl() }
        let rtA = try XCTUnwrap(modelA.selected)
        rtA.setVMStateForTesting(.running)
        rtA.onStopForTesting = { _ in
            // Intentionally never acknowledge stop to simulate a wedged VM.
        }
        let delegateA = AppDelegate(model: modelA, exportDiagnosticsAction: { _ in })
        delegateA.quitWatchdogGraceForTesting = 0.15
        let forced = expectation(description: "quit watchdog fired")
        delegateA.onForceQuitForTesting = { forced.fulfill() }

        let replyA = delegateA.applicationShouldTerminate(NSApp)
        XCTAssertEqual(replyA, .terminateLater)
        wait(for: [forced], timeout: 2)

        // Case B: stopAll drains before grace → watchdog is cancelled and never fires.
        let rootB = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-lifecycle-b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootB.appendingPathComponent("accounts"), withIntermediateDirectories: true)
        try Data("3\n".utf8).write(to: rootB.appendingPathComponent("layout-version"))
        defer { try? FileManager.default.removeItem(at: rootB) }
        let storeB = AccountStore(paths: CCHPaths(root: rootB))
        try storeB.prepareDirectories()
        let idB = try XCTUnwrap(AccountID("cc02"))
        try storeB.save(AccountConfig(id: idB, displayName: "测试账号2", macAddress: "02:00:00:00:00:02",
                                      cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: ""))
        let modelB = try AppModel(paths: storeB.paths)
        defer { modelB.shutdownControl() }
        let rtB = try XCTUnwrap(modelB.selected)
        rtB.setVMStateForTesting(.running)
        let drained = expectation(description: "quit drained")
        let hasDrained = OSAllocatedUnfairLock(initialState: false)
        rtB.onStopForTesting = { finish in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                finish()
                hasDrained.withLock { $0 = true }
                drained.fulfill()
            }
        }
        let delegateB = AppDelegate(model: modelB, exportDiagnosticsAction: { _ in })
        delegateB.quitWatchdogGraceForTesting = 0.25
        let unexpectedForce = expectation(description: "watchdog must not fire after drain")
        unexpectedForce.isInverted = true
        // A stalled main thread may drain after the grace; firing before the drain is then correct.
        delegateB.onForceQuitForTesting = { if hasDrained.withLock({ $0 }) { unexpectedForce.fulfill() } }

        let replyB = delegateB.applicationShouldTerminate(NSApp)
        XCTAssertEqual(replyB, .terminateLater)
        wait(for: [drained], timeout: 5)
        XCTAssertEqual(delegateB.applicationShouldTerminate(NSApp), .terminateNow)
        wait(for: [unexpectedForce], timeout: 0.45)
    }
}

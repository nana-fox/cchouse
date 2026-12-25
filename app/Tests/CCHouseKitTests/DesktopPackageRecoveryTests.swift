import AppKit
import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

@MainActor
final class DesktopPackageRecoveryTests: XCTestCase {
    private func eventually(timeout: Duration = .seconds(2), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    func testExitFailureClearsAfterDelayedStopAndAfterReboot() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime, guest = f.guest
        let key = ObjectIdentifier(rt)
        f.ping(capabilities: [DesktopGuest.controlCapability, DesktopGuest.appsCapability], build: nil)
        let hello = try await guest.request("desktop_hello")
        try await guest.reply(hello, ["events": ["desktop_state"]])
        let initial = try await guest.request("desktop_status")
        let first = DesktopGuest.newID()
        try await guest.reply(initial, guest.snapshot(installed: true, window: first))
        let policy = try await guest.request("desktop_policy")

        func failExit(_ instance: String) async throws {
            XCTAssertEqual(model.desktopRow(for: rt)?.spec.exit, .available)
            model.exitDesktop(rt)
            XCTAssertEqual(model.desktopRow(for: rt)?.spec.exit, .progress)
            let query = try await guest.request("desktop_status")
            try await guest.reply(query, guest.snapshot(installed: true, window: instance))
            let exit = try await guest.request("desktop_exit")
            XCTAssertEqual(exit["instance_id"]?.string, instance)
            try await guest.reply(exit, ["ok": false, "code": "stop_unverified"])
            try await eventually { model.desktopActions[key]?.failure == .stopUnverified }
            XCTAssertEqual(model.desktopRow(for: rt)?.spec.open, .disabled)
        }

        try await failExit(first)
        try await guest.state(policy, window: nil)
        XCTAssertNil(rt.desktopApps.presentation.knownActiveVersion)
        XCTAssertNil(model.desktopActions[key])
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.open, .current, model.desktopRow(for: rt)?.spec.text ?? "no row")
        let second = DesktopGuest.newID()
        try await guest.state(policy, window: second)
        try await failExit(second)
        f.channel.dropConnection()
        XCTAssertNotNil(rt.desktopApps.presentation.knownActiveVersion)
        XCTAssertFalse(rt.desktopApps.presentation.canExit)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.open, .disabled)
        rt.teardown(error: nil)
        XCTAssertNil(model.desktopActions[key])
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.open, .current, model.desktopRow(for: rt)?.spec.text ?? "no row")
        let next = try Link(channel: f.channel, boot: f.boot)
        defer { next.close() }
        try f.restart()
        f.ping(capabilities: [DesktopGuest.controlCapability, DesktopGuest.appsCapability], build: nil)
        try await next.guest.handshake(installed: true, window: DesktopGuest.newID())
        try await eventually { rt.desktopApps.presentation.canExit }
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.open, .current, model.desktopRow(for: rt)?.spec.text ?? "no row")
    }

    func testExitCannotRetargetReplacementDuringPreflight() async throws {
        let fixture = try Fixture(installed: true)
        defer { fixture.close() }
        let original = DesktopGuest.newID(), replacement = DesktopGuest.newID()
        let guest = fixture.guest, apps = fixture.runtime.desktopApps
        try await fixture.serve { try await $0.handshake(installed: true, window: original) }.value
        try await eventually { apps.presentation.canExit }
        let target = try XCTUnwrap(apps.exitTarget)
        let exit = Task { try await apps.exit(target) }
        let query = try await guest.request("desktop_status")
        try await guest.reply(query, guest.snapshot(installed: true, window: replacement))
        try await eventually { fixture.runtime.desktopAppProjection.installed?.instance == replacement }
        let operations = try await guest.drain()
        XCTAssertFalse(operations.contains("desktop_exit"))
        _ = try? await exit.value
        XCTAssertTrue(apps.presentation.canExit)
    }

    func testExhaustionAllowsOnlyManualStatusRetry() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), guest = f.guest, rt = f.runtime
        let capabilities = [DesktopGuest.controlCapability, DesktopGuest.appsCapability]
        f.ping(capabilities: capabilities, build: nil)
        let hello = try await guest.request("desktop_hello")
        try await guest.reply(hello, ["events": []])
        for _ in 0..<3 {
            let status = try await guest.request("desktop_status", timeout: .seconds(7))
            XCTAssertEqual(status["client_session_id"], hello["client_session_id"])
            XCTAssertFalse(rt.desktopApps.presentation.hasControl)
            // Leave all three status requests unanswered, including the final attempt.
        }
        try await eventually(timeout: .seconds(5)) { model.desktopRow(for: rt)?.spec.open == .reconnect }
        f.ping(capabilities: capabilities, build: nil)
        let traffic = try await guest.drain()
        XCTAssertTrue(traffic.isEmpty)
        model.requestDesktopOpen(rt)
        let query = try await guest.request("desktop_status")
        XCTAssertEqual(query["client_session_id"], hello["client_session_id"])
        try await guest.reply(query, guest.snapshot(installed: true, window: DesktopGuest.newID()))
        try await eventually { model.desktopRow(for: rt)?.spec.open == .current }
        let operations = try await guest.drain()
        XCTAssertTrue(operations.allSatisfy { $0 == "desktop_policy" })
    }

    func testLostHelloRedialsAfterSuccessfulPing() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let runtime = fixture.runtime
        runtime.confirmGuestPing(for: try XCTUnwrap(runtime.readyVM), body: [
            "guestd_boot_id": .string(fixture.boot), "capabilities": .array([.string(DesktopGuest.controlCapability)])
        ])
        let lost = try await fixture.guest.request("desktop_hello")
        let requested = try XCTUnwrap(lost["events"]?.strings)
        XCTAssertTrue(requested.contains(DesktopGuest.EventName.state.rawValue))
        XCTAssertFalse(requested.contains(DesktopGuest.EventName.oauth.rawValue))
        XCTAssertFalse(runtime.awaitingGuestStartup)
        XCTAssertFalse(runtime.desktopApps.presentation.hasControl)
        try await eventually(timeout: .seconds(5)) { !fixture.channel.isConnected }
        let operations = try await fixture.guest.drain()
        XCTAssertFalse(operations.contains("desktop_hello"))
        let boot = DesktopGuest.newID()
        let next = try Link(channel: fixture.channel, boot: boot)
        defer { next.close() }
        runtime.confirmGuestPing(for: try XCTUnwrap(runtime.readyVM), body: [
            "guestd_boot_id": .string(boot), "capabilities": .array([.string(DesktopGuest.controlCapability)])
        ])
        let fresh = try await next.guest.request("desktop_hello")
        XCTAssertEqual(fresh["guestd_boot_id"]?.string, boot)
        XCTAssertNotEqual(fresh["client_session_id"], lost["client_session_id"])
        try await fixture.guest.reply(lost, ["events": []])
        XCTAssertFalse(runtime.desktopApps.presentation.hasControl)
        try await next.guest.reply(fresh, ["events": []])
        let query = try await next.guest.request("desktop_status")
        XCTAssertEqual(query["client_session_id"], fresh["client_session_id"])
        try await next.guest.reply(query, next.guest.snapshot())
        try await eventually { runtime.desktopApps.presentation.hasControl }
    }

    func testLostHelloRetriesAfterShortControlRequest() async throws {
        try await checkPendingRequest(outlastsBudget: false)
    }

    func testLostHelloLeavesLongControlRequestIntactUntilManualRetry() async throws {
        try await checkPendingRequest(outlastsBudget: true)
    }

    private func checkPendingRequest(outlastsBudget: Bool) async throws {
        let f = try Fixture()
        defer { f.close() }
        let apps = f.runtime.desktopApps
        f.ping(capabilities: [DesktopGuest.controlCapability], build: nil)
        let lost = try await f.guest.request("desktop_hello")
        var replies = 0
        f.channel.send(.claudeStatus, timeout: 30) { result in
            if case .failure(let error) = result { XCTFail("Interrupted unrelated request: \(error)") }
            replies += 1
        }
        let other = try await f.guest.request("claude_status")
        // Wait for the first redial decision, not just the hello timeout.
        try await eventually(timeout: .seconds(5)) { apps.attempts == 2 || apps.handshakeFailed }
        XCTAssertFalse(apps.handshakeFailed)
        XCTAssertEqual(apps.attempts, 2)
        XCTAssertFalse(apps.hasControl)
        if outlastsBudget {
            try await eventually(timeout: .seconds(3)) { apps.handshakeFailed }
            XCTAssertEqual(apps.attempts, 3)
        }
        XCTAssertTrue(f.channel.isConnected)
        XCTAssertTrue(f.channel.hasPendingRequests)
        XCTAssertEqual(replies, 0)
        let id = try XCTUnwrap(other["id"]?.string)
        f.channel.handle(try JSONSerialization.data(withJSONObject: ["id": id, "ok": true]))
        XCTAssertEqual(replies, 1)
        XCTAssertFalse(f.channel.hasPendingRequests)
        if outlastsBudget {
            XCTAssertTrue(apps.handshakeFailed)
            apps.retryHandshake()
        }
        try await eventually(timeout: .seconds(3)) { !f.channel.isConnected || apps.handshakeFailed }
        XCTAssertFalse(apps.handshakeFailed)
        guard !f.channel.isConnected else { return XCTFail("Expected a redial") }
        let extra = try await f.guest.drain()
        XCTAssertTrue(extra.isEmpty)
        let next = try Link(channel: f.channel, boot: f.boot)
        defer { next.close() }
        f.ping(capabilities: [DesktopGuest.controlCapability], build: nil)
        let fresh = try await next.guest.request("desktop_hello")
        XCTAssertNotEqual(fresh["client_session_id"], lost["client_session_id"])
        try await next.guest.reply(fresh, ["events": []])
        let status = try await next.guest.request("desktop_status")
        XCTAssertFalse(apps.hasControl)
        try await next.guest.reply(status, next.guest.snapshot())
        try await eventually { apps.hasControl }
        XCTAssertEqual(replies, 1)
    }

    func testFirstStatusBatchAdvancesToReadySession() async throws {
        try await checkStatusBatch(generation: 0, session: "starting")
        try await checkStatusBatch(generation: 1, session: "keyring_unavailable")
    }

    private func checkStatusBatch(generation: Int, session: String) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.ping(capabilities: [DesktopGuest.controlCapability], build: nil)
        let hello = try await f.guest.request("desktop_hello")
        try await f.guest.reply(hello, ["events": ["desktop_state"], "session_generation": generation])
        let status = try await f.guest.request("desktop_status")
        var snapshot = f.guest.snapshot()
        snapshot["device"] = "ready"
        snapshot["resource"] = "ready"
        snapshot["session"] = session
        snapshot["guestd_boot_id"] = f.boot
        snapshot["client_session_id"] = try XCTUnwrap(status["client_session_id"]?.string)
        snapshot["session_generation"] = generation
        var event = snapshot
        event.removeValue(forKey: "focus")
        event["event"] = "desktop_state"
        event["session_generation"] = 1
        event["session"] = "ready"
        snapshot["id"] = try XCTUnwrap(status["id"]?.string)
        snapshot["ok"] = true
        XCTAssertFalse(f.runtime.desktopApps.hasControl)
        XCTAssertNil(f.runtime.desktopAppProjection.guest)

        // A single read dispatches both lines before the awaiting task can resume.
        var splitter = LineSplitter()
        var data = Data()
        for frame in [snapshot, event] {
            data.append(try JSONSerialization.data(withJSONObject: frame))
            data.append(10)
        }
        for line in splitter.feed(data) { f.channel.handle(line) }
        XCTAssertTrue(f.runtime.desktopApps.hasControl)
        XCTAssertEqual(f.runtime.desktopAppProjection.guest?.session, .ready)
        guard f.runtime.desktopAppProjection.guest?.session == .ready else { return }
        _ = try await f.guest.request("ping")
        let policy = try await f.guest.request("desktop_policy")
        XCTAssertEqual(policy["session_generation"]?.uint64, 1)
        XCTAssertEqual(f.runtime.desktopAppProjection.guest?.session, .ready)
    }

    func testUnsentHelloRetriesOnOriginalTransport() async throws {
        let f = try Fixture()
        defer { f.close() }
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        f.writer.afterPendingWrites { _ = unblock.wait(timeout: .now() + 8) }
        f.ping(capabilities: [DesktopGuest.controlCapability], build: nil)
        try await eventually { f.channel.hasPendingRequests }
        try await eventually(timeout: .seconds(4)) { !f.channel.hasPendingRequests }
        XCTAssertTrue(f.channel.isConnected)
        unblock.signal()
        try await f.guest.handshake()
        try await eventually { f.runtime.desktopApps.presentation.hasControl }
    }

    func testRedialBudgetSpansConnectionsAndManualRetryStartsFresh() async throws {
        let f = try Fixture()
        defer { f.close() }
        var links: [Link] = []
        defer { for link in links.reversed() { link.close() } }
        for attempt in 1...3 {
            let guest = links.last?.guest ?? f.guest
            f.ping(capabilities: [DesktopGuest.controlCapability], build: nil)
            let frame = try await guest.request("desktop_hello")
            try await guest.reply(frame, ["ok": false, "code": "stale_generation"])
            if attempt < 3 {
                try await eventually(timeout: .seconds(4)) { !f.channel.isConnected }
                links.append(try Link(channel: f.channel, generation: attempt + 1, boot: f.boot))
            }
        }
        try await eventually { f.runtime.desktopApps.handshakeFailed }
        XCTAssertTrue(f.channel.isConnected)
        f.ping(capabilities: [DesktopGuest.controlCapability], build: nil)
        XCTAssertTrue(f.runtime.desktopApps.handshakeFailed)
        f.runtime.desktopApps.retryHandshake()
        try await eventually { !f.channel.isConnected }
        let next = try Link(channel: f.channel, generation: 4, boot: f.boot)
        links.append(next)
        f.ping(capabilities: [DesktopGuest.controlCapability], build: nil)
        try await next.guest.handshake()
        try await eventually { f.runtime.desktopApps.presentation.hasControl }
    }

    func testUnacknowledgedDesktopPolicyDisconnectsPendingPause() async throws {
        let f = try Fixture()
        defer { f.close() }
        let rt = f.runtime
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        defer { rt.finishOperation(permit) }
        try await f.serve { try await $0.handshake() }.value
        _ = try await f.guest.request("desktop_policy")
        let pause = Task { try await rt.chromiumPause(ttlSecs: 180) }
        defer { pause.cancel() }
        _ = try await f.guest.request("chromium_pause")
        rt.desktopApps.permissionChanged()
        _ = try await f.guest.request("desktop_policy", acknowledgePolicy: false)
        try await eventually(timeout: .seconds(5)) { !f.channel.isConnected }
        do {
            _ = try await pause.value
            XCTFail("The channel cannot admit an unacknowledged policy")
        } catch {
            XCTAssertEqual((error as? GuestChannelError)?.kind, .disconnected)
        }
    }

    func testSharedChannelNotRedialedDuringExportOrUnsettledShare() async throws {
        let f = try Fixture()
        defer { f.close() }
        let rt = f.runtime
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        var cancelled = false
        rt.registerOperationCancel { cancelled = true }
        f.ping(capabilities: [DesktopGuest.controlCapability], build: nil)
        let frame = try await f.guest.request("desktop_hello")
        try await f.guest.reply(frame, ["ok": false, "code": "stale_generation"])
        try await eventually { rt.desktopApps.handshakeFailed }
        rt.desktopApps.retryHandshake()
        XCTAssertTrue(f.channel.isConnected)
        XCTAssertFalse(cancelled)
        XCTAssertEqual(rt.operation, permit)
        rt.finishOperation(permit)
        rt.shareFence.connected(.init(["guestd_boot_id": .string(f.boot), "capabilities": .array([.string("share_fence")])]))
        XCTAssertFalse(rt.allowsDesktopRedial)
        rt.desktopApps.retryHandshake()
        try await eventually { rt.desktopApps.handshakeFailed }
        XCTAssertTrue(f.channel.isConnected)
    }

    func testFailedIncompleteJobRetainsInstallUntilVMStops() async throws {
        let f = try Fixture(pending: true)
        defer { f.close() }
        let rt = f.runtime
        let pending = try XCTUnwrap(f.record().pending)
        try await f.serve { guest in
            try await guest.handshake()
            let query = try await guest.request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, pending.jobID)
            var snapshot = guest.snapshot(incomplete: true)
            snapshot["job"] = ["job_id": pending.jobID, "app_id": DesktopGuest.appID,
                               "kind": "install", "state": "failed", "code": "package_failed"]
            try await guest.reply(query, snapshot)
        }.value
        try await eventually { rt.operation == nil && rt.desktopAppProjection.job?.state == .failed }
        XCTAssertEqual(try f.record().pending, pending)
        XCTAssertTrue(rt.store.desktopCatalog.hasActiveDesktopInstall)
        rt.teardown(error: nil)
        XCTAssertFalse(rt.store.desktopCatalog.hasActiveDesktopInstall)
    }

    func testSuccessfulHandshakeDefersPendingJobUntilPermitReleased() async throws {
        let f = try Fixture(pending: true)
        defer { f.close() }
        let rt = f.runtime, guest = f.guest
        let pending = try XCTUnwrap(f.record().pending)
        let permit = try XCTUnwrap(rt.beginOperation(.desktopApps))
        try await f.serve { try await $0.handshake() }.value
        try await eventually { rt.desktopApps.presentation.hasControl }
        let traffic = try await guest.drain()
        XCTAssertTrue(traffic.allSatisfy { $0 == "desktop_policy" })
        XCTAssertEqual(rt.operation, permit)
        rt.finishOperation(permit)
        let query = try await guest.request("desktop_status")
        XCTAssertEqual(query["job_id"]?.string, pending.jobID)
        try await guest.reply(query, ["ok": false, "code": "invalid_request"])
        try await guest.proveMissing(lease: pending.jobID)
        let release = try await guest.request("desktop_release")
        try await guest.reply(release, ["lease_id": pending.jobID])
        try await eventually { rt.operation == nil }
        XCTAssertNil(try f.record().pending)
    }

    func testLegacyAndCancelledHelloNeverGrantControl() async throws {
        let f = try Fixture()
        defer { f.close() }
        f.ping(capabilities: [], build: nil)
        XCTAssertTrue(f.runtime.desktopApps.presentation.legacy)
        XCTAssertFalse(f.channel.hasPendingRequests)
        f.ping(capabilities: [DesktopGuest.controlCapability], build: nil)
        let hello = try await f.guest.request("desktop_hello")
        f.runtime.closeAdmission()
        try await f.guest.reply(hello, ["events": []])
        let traffic = try await f.guest.drain()
        XCTAssertTrue(traffic.isEmpty)
        XCTAssertFalse(f.runtime.desktopApps.presentation.hasControl)
        XCTAssertFalse(f.runtime.desktopApps.handshakeFailed)
    }

    func testLateExitReplyCannotReplaceNewInstanceAction() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime, guest = f.guest
        f.ping(capabilities: [DesktopGuest.controlCapability, DesktopGuest.appsCapability], build: nil)
        let hello = try await guest.request("desktop_hello")
        try await guest.reply(hello, ["events": ["desktop_state"]])
        let initial = try await guest.request("desktop_status")
        let first = DesktopGuest.newID(), next = DesktopGuest.newID()
        try await guest.reply(initial, guest.snapshot(installed: true, window: first))
        let policy = try await guest.request("desktop_policy")
        model.exitDesktop(rt)
        let preflight = try await guest.request("desktop_status")
        try await guest.reply(preflight, guest.snapshot(installed: true, window: first))
        let oldExit = try await guest.request("desktop_exit")
        try await guest.state(policy, window: next)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.exit, .available)
        try await guest.state(policy, window: nil, stoppedInstance: first)
        XCTAssertEqual(rt.desktopAppProjection.installed?.instance, next)
        model.exitDesktop(rt)
        let newQuery = try await guest.request("desktop_status")
        try await guest.reply(oldExit, ["ok": false, "code": "stop_unverified"])
        try await guest.reply(newQuery, guest.snapshot(installed: true, window: next))
        let newExit = try await guest.request("desktop_exit")
        XCTAssertEqual(newExit["instance_id"]?.string, next)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.exit, .progress)
        try await guest.reply(newExit, ["ok": false, "code": "busy"])
        try await eventually { model.desktopActions[ObjectIdentifier(rt)]?.failure == .exit }
        try await guest.state(policy, window: nil, installed: false)
        XCTAssertNil(model.desktopActions[ObjectIdentifier(rt)])
        XCTAssertNil(rt.desktopApps.presentation.knownActiveVersion)
        XCTAssertNil(rt.desktopApps.presentation.installed)
    }

    func testFirstStatusTimeoutKeepsHelloContextWithoutGrantingControl() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let guest = fixture.guest, apps = fixture.runtime.desktopApps
        fixture.ping(capabilities: [DesktopGuest.controlCapability], build: nil)
        let hello = try await guest.request("desktop_hello")
        try await guest.reply(hello, ["events": []])
        let first = try await guest.request("desktop_status")
        XCTAssertFalse(apps.presentation.hasControl)
        let second = try await guest.request("desktop_status", timeout: .seconds(5))
        XCTAssertEqual(second["client_session_id"], first["client_session_id"])
        try await guest.reply(first, guest.snapshot(installed: true, window: DesktopGuest.newID()))
        XCTAssertFalse(apps.presentation.hasControl)
        XCTAssertNil(fixture.runtime.desktopAppProjection.guest)
        try await guest.reply(second, guest.snapshot().merging(["session_generation": 2]) { _, v in v })
        try await eventually { apps.presentation.hasControl }
        XCTAssertNotNil(fixture.runtime.desktopAppProjection.guest)
    }

    func testStableReconnectResendsLaunchPermissionWithoutCatalogRefresh() async throws {
        let fixture = try Fixture(installed: true, share: true, fixed: true)
        defer { fixture.close() }
        let runtime = fixture.runtime
        let vm = try XCTUnwrap(runtime.readyVM)
        let gate = runtime.hostRevocation.netGate
        runtime.gatewayDidArm(4, generation: gate.current)
        runtime.gatewayStateChanged(.pausedDisconnected, epoch: 4, instance: vm)
        let generation = gate.advance()
        let start = ContinuousClock.now
        runtime.gatewayDidArm(8, generation: generation)
        runtime.gatewayStateChanged(.connected, epoch: 8, instance: vm)
        XCTAssertTrue(runtime.netConnected)
        XCTAssertFalse(runtime.desktopNetworkReady)
        fixture.ping(capabilities: [DesktopGuest.controlCapability, DesktopGuest.appsCapability], build: nil)
        let instance = DesktopGuest.newID()
        try await fixture.guest.handshake(installed: true, window: instance)
        let denied = try await fixture.guest.request("desktop_policy")
        XCTAssertEqual(denied["allow_launch"]?.bool, false)
        let previous = try XCTUnwrap(denied["policy_generation"]?.uint64)
        runtime.finishReconnectStabilityCheck(epoch: 8, generation: generation, now: start + .seconds(29))
        XCTAssertEqual(runtime.retryCount, 1)
        runtime.finishReconnectStabilityCheck(epoch: 8, generation: generation, now: .now + .seconds(30))
        XCTAssertTrue(runtime.desktopNetworkReady)
        XCTAssertEqual(runtime.desktopAppProjection.admission, .available)
        let allowed = try await fixture.guest.request("desktop_policy")
        XCTAssertEqual(allowed["allow_launch"]?.bool, true)
        XCTAssertGreaterThan(try XCTUnwrap(allowed["policy_generation"]?.uint64), previous)
        let focus = Task { try await runtime.desktopApps.focusApp() }
        let activation = try await fixture.guest.request("desktop_activate")
        XCTAssertEqual(activation["policy_generation"], allowed["policy_generation"])
        XCTAssertEqual(activation["instance_id"]?.string, instance)
        try await fixture.guest.reply(activation, [
            "focus_id": try XCTUnwrap(activation["focus_id"]?.string),
            "focus": ["target": "app", "app_id": DesktopGuest.appID, "instance_id": instance]
        ])
        try await focus.value
        XCTAssertEqual(runtime.desktopAppProjection.focus, .app(instance: instance))
    }

    func testFocusAppDecoupledFromNetworkTicketWhilePreservingGates() async throws {
        let fixture = try Fixture(installed: true, share: true, fixed: true)
        defer { fixture.close() }
        let runtime = fixture.runtime
        let vm = try XCTUnwrap(runtime.readyVM)
        let gate = runtime.hostRevocation.netGate
        let generation = gate.current
        runtime.gatewayDidArm(4, generation: generation)
        runtime.gatewayStateChanged(.connected, epoch: 4, instance: vm)
        XCTAssertTrue(runtime.desktopNetworkReady)
        XCTAssertTrue(runtime.desktopNetworkTicket()())

        fixture.ping(capabilities: [DesktopGuest.controlCapability, DesktopGuest.appsCapability], build: nil)
        let instance = DesktopGuest.newID()
        let hello = try await fixture.guest.request("desktop_hello")
        try await fixture.guest.reply(hello, ["events": ["desktop_state"]])
        let initial = try await fixture.guest.request("desktop_status")
        try await fixture.guest.reply(initial, fixture.guest.snapshot(installed: true, window: instance))
        let allowed = try await fixture.guest.request("desktop_policy")
        XCTAssertEqual(allowed["allow_launch"]?.bool, true)
        try await eventually { runtime.desktopAppProjection.admission == .available }

        // Transient forwarding revocation makes desktopNetworkTicket() return false while the app
        // window already exists and admission stays available: focusApp() must still succeed.
        gate.revokeForwarding(ifCurrent: generation)
        XCTAssertFalse(runtime.desktopNetworkTicket()())
        let focus = Task { try await runtime.desktopApps.focusApp() }
        let activation = try await fixture.guest.request("desktop_activate")
        XCTAssertEqual(activation["target"]?.string, "app")
        XCTAssertEqual(activation["instance_id"]?.string, instance)
        XCTAssertEqual(activation["policy_generation"], allowed["policy_generation"])
        try await fixture.guest.reply(activation, [
            "focus_id": try XCTUnwrap(activation["focus_id"]?.string),
            "focus": ["target": "app", "app_id": DesktopGuest.appID, "instance_id": instance],
        ])
        try await focus.value
        XCTAssertEqual(runtime.desktopAppProjection.focus, .app(instance: instance))

        // Re-arm network gate before lifecycle/policy checks so post-backup policy sync succeeds.
        let nextGen = gate.advance()
        runtime.gatewayDidArm(5, generation: nextGen)
        runtime.gatewayStateChanged(.connected, epoch: 5, instance: vm)
        XCTAssertTrue(runtime.desktopNetworkTicket()())

        // Backup lease (operation + quiesce) must still refuse focusApp().
        let backupPermit = try XCTUnwrap(runtime.beginOperation(.exportBackup))
        let freezeTask = Task { try await runtime.desktopApps.freezeForBackup(backupPermit) }
        let quiesce = try await fixture.guest.request("desktop_quiesce")
        let lease = try XCTUnwrap(quiesce["lease_id"]?.string)
        try await fixture.guest.reply(quiesce, [
            "quiescence": ["lease_id": lease, "purpose": "backup", "state": "clear"],
        ])
        try await freezeTask.value
        do {
            try await runtime.desktopApps.focusApp()
            XCTFail("focusApp must reject while backup lease is active")
        } catch {
            XCTAssertEqual(error as? DesktopGuest.Code, .notAllowed)
        }
        let releaseTask = Task { try await runtime.desktopApps.releaseBackup(backupPermit) }
        let releaseReq = try await fixture.guest.request("desktop_release")
        try await fixture.guest.reply(releaseReq, ["lease_id": lease])
        try await releaseTask.value
        runtime.finishOperation(backupPermit)
        let afterBackupPolicy = try await fixture.guest.request("desktop_policy")
        try await eventually { runtime.desktopAppProjection.admission == .available }

        // Dropping the window (hasWindow == false) must still refuse focusApp() with .noWindow.
        try await fixture.guest.state(afterBackupPolicy, window: nil, installed: true)
        try await eventually { runtime.desktopAppProjection.installed?.hasWindow == false }
        do {
            try await runtime.desktopApps.focusApp()
            XCTFail("focusApp must reject when hasWindow == false")
        } catch {
            XCTAssertEqual(error as? DesktopGuest.Code, .noWindow)
        }

        // Restore window, then revoke the installed version: focusApp() must reject with .notAllowed.
        try await fixture.guest.state(afterBackupPolicy, window: instance, installed: true)
        try await eventually { runtime.desktopAppProjection.installed?.hasWindow == true }
        let revokedLedger: [String: Any] = [
            "version": 1,
            "serial": 2,
            "payload_sha256": String(repeating: "a", count: 64),
            "issued_at": "2026-01-01T00:00:00Z",
            "revoked": [["id": DesktopGuest.appID, "version": "1.0"]],
        ]
        try FileOps.writeAtomically(
            JSONSerialization.data(withJSONObject: revokedLedger),
            to: runtime.paths.appIndexStateFile,
            mode: 0o600
        )
        runtime.store.desktopCatalog.reload()
        runtime.desktopApps.catalogChanged()
        _ = try await fixture.guest.request("desktop_policy")
        try await eventually { runtime.desktopAppProjection.admission == .revoked }
        do {
            try await runtime.desktopApps.focusApp()
            XCTFail("focusApp must reject a revoked version")
        } catch {
            XCTAssertEqual(error as? DesktopGuest.Code, .notAllowed)
        }
    }

    private final class OfflineURLProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }

    func testActivateAppStillRequiresNetworkTicket() async throws {
        let fixture = try Fixture(installed: true, share: true, fixed: true)
        defer { fixture.close() }
        let runtime = fixture.runtime
        let vm = try XCTUnwrap(runtime.readyVM)
        let gate = runtime.hostRevocation.netGate
        let generation = gate.current
        runtime.gatewayDidArm(4, generation: generation)
        runtime.gatewayStateChanged(.connected, epoch: 4, instance: vm)

        let catalog = runtime.store.desktopCatalog
        catalog.artifacts = DesktopArtifactStore(
            paths: runtime.paths,
            https: PluginHTTPS(testProtocol: OfflineURLProtocol.self)
        )
        catalog.reload()

        fixture.ping(capabilities: [DesktopGuest.controlCapability, DesktopGuest.appsCapability], build: nil)
        let instance = DesktopGuest.newID()
        try await fixture.guest.handshake(installed: true, window: instance)
        _ = try await fixture.guest.request("desktop_policy")
        try await eventually { runtime.desktopAppProjection.admission == .available }

        let activateTask = Task { try await runtime.desktopApps.activateApp() }
        let statusReq = try await fixture.guest.request("desktop_status")
        // Answer any policy sync triggered by refreshBeforeOpen before revoking forwarding so
        // activateApp reaches focusApp(requireNetworkTicket: true) with admission == .available.
        _ = try await fixture.guest.drain()
        gate.revokeForwarding(ifCurrent: generation)
        XCTAssertFalse(runtime.desktopNetworkTicket()())
        try await fixture.guest.reply(statusReq, fixture.guest.snapshot(installed: true, window: instance))

        do {
            try await activateTask.value
            XCTFail("activateApp must still require launchTicket/network ticket")
        } catch {
            XCTAssertEqual(error as? DesktopGuest.Code, .stopUnverified)
        }
        let extra = try await fixture.guest.drain()
        XCTAssertFalse(extra.contains("desktop_activate"), "activateApp must not transmit desktop_activate when network ticket is revoked: \(extra)")
    }

    func testFocusAppSucceedsWhileNetworkDisconnectedAndActivateAppRejects() async throws {
        let fixture = try Fixture(installed: true, share: true, fixed: true)
        defer { fixture.close() }
        let runtime = fixture.runtime
        let vm = try XCTUnwrap(runtime.readyVM)
        let gate = runtime.hostRevocation.netGate
        let generation = gate.current
        runtime.gatewayDidArm(4, generation: generation)
        runtime.gatewayStateChanged(.connected, epoch: 4, instance: vm)
        XCTAssertTrue(runtime.desktopNetworkReady)

        let catalog = runtime.store.desktopCatalog
        catalog.artifacts = DesktopArtifactStore(
            paths: runtime.paths,
            https: PluginHTTPS(testProtocol: OfflineURLProtocol.self)
        )
        catalog.reload()

        fixture.ping(capabilities: [DesktopGuest.controlCapability, DesktopGuest.appsCapability], build: nil)
        let instance = DesktopGuest.newID()
        try await fixture.guest.handshake(installed: true, window: instance)
        let initialPolicy = try await fixture.guest.request("desktop_policy")
        XCTAssertEqual(initialPolicy["allow_launch"]?.bool, true)
        try await eventually { runtime.desktopAppProjection.admission == .available }

        // Real network disconnect/pause drives desktopNetworkReady to false and projection admission to .offline.
        runtime.gatewayStateChanged(.pausedDisconnected, epoch: 4, instance: vm)
        XCTAssertFalse(runtime.desktopNetworkReady)
        XCTAssertEqual(runtime.desktopAppProjection.admission, .offline)
        let offlinePolicy = try await fixture.guest.request("desktop_policy")
        XCTAssertEqual(offlinePolicy["allow_launch"]?.bool, false)

        // Existing window focus via focusApp() must still succeed while offline.
        let focus = Task { try await runtime.desktopApps.focusApp() }
        let activation = try await fixture.guest.request("desktop_activate")
        XCTAssertEqual(activation["target"]?.string, "app")
        XCTAssertEqual(activation["instance_id"]?.string, instance)
        XCTAssertEqual(activation["policy_generation"], offlinePolicy["policy_generation"])
        try await fixture.guest.reply(activation, [
            "focus_id": try XCTUnwrap(activation["focus_id"]?.string),
            "focus": ["target": "app", "app_id": DesktopGuest.appID, "instance_id": instance],
        ])
        try await focus.value
        XCTAssertEqual(runtime.desktopAppProjection.focus, .app(instance: instance))

        // Explicit overview open via activateApp() must still reject while offline.
        let activateTask = Task { try await runtime.desktopApps.activateApp() }
        let statusReq = try await fixture.guest.request("desktop_status")
        _ = try await fixture.guest.drain()
        try await fixture.guest.reply(statusReq, fixture.guest.snapshot(installed: true, window: instance))
        do {
            try await activateTask.value
            XCTFail("activateApp must reject while desktopNetworkReady is false")
        } catch {
            XCTAssertEqual(error as? DesktopGuest.Code, .notAllowed)
        }
        let extra = try await fixture.guest.drain()
        XCTAssertFalse(extra.contains("desktop_activate"), "activateApp must not transmit desktop_activate while offline: \(extra)")

        // Even while offline, revocation must still be enforced by focusApp().
        let revokedLedger: [String: Any] = [
            "version": 1,
            "serial": 2,
            "payload_sha256": String(repeating: "a", count: 64),
            "issued_at": "2026-01-01T00:00:00Z",
            "revoked": [["id": DesktopGuest.appID, "version": "1.0"]],
        ]
        try FileOps.writeAtomically(
            JSONSerialization.data(withJSONObject: revokedLedger),
            to: runtime.paths.appIndexStateFile,
            mode: 0o600
        )
        catalog.reload()
        runtime.desktopApps.catalogChanged()
        _ = try await fixture.guest.request("desktop_policy")
        do {
            try await runtime.desktopApps.focusApp()
            XCTFail("focusApp must still reject a revoked version even while offline")
        } catch {
            XCTAssertEqual(error as? DesktopGuest.Code, .notAllowed)
        }
    }

    func testGlobalRemovalResumesOnlyBusyAccountAfterRestart() async throws {
        _ = NSApplication.shared
        let a = try Fixture(installed: true)
        defer { a.close() }
        let b = try Fixture(installed: true, sharedStore: a.runtime.store, name: "second")
        defer { b.close() }
        let paths = a.runtime.paths
        let catalog = a.runtime.store.desktopCatalog
        await catalog.startupSweep?.value
        let digest = try XCTUnwrap(a.record().apps.first?.digest)
        let bundle = ["app_version": "1.0", "base_disk_id": digest, "manifest_sha256": digest]
        let entry: [String: Any] = ["id": DesktopGuest.appID, "name": DesktopAppUX.name,
                                    "state": "cached", "bundles": [bundle]]
        let bytes = try JSONSerialization.data(withJSONObject: ["version": 1, "entries": [entry]])
        try FileOps.writeAtomically(bytes, to: paths.appLibraryFile, mode: 0o600)
        catalog.reload()

        let busy = a.serve { guest in
            try await guest.handshake(installed: true)
            let status = try await guest.request("desktop_status")
            try await guest.reply(status, guest.snapshot(installed: true))
            let freeze = try await guest.request("desktop_quiesce")
            let lease = try XCTUnwrap(freeze["lease_id"]?.string)
            try await guest.reply(freeze, ["quiescence": ["lease_id": lease, "purpose": "package", "state": "busy"]])
            try await guest.release(lease)
        }
        let settled = b.serve { guest in
            try await guest.handshake(installed: true)
            try await guest.completeUninstall()
        }
        defer { busy.cancel(); settled.cancel() }
        do {
            try await catalog.remove(using: [a.runtime, b.runtime])
            XCTFail("The first account is busy")
        } catch { XCTAssertEqual(error as? DesktopGuest.Code, .busy) }
        try await busy.value
        try await settled.value
        XCTAssertTrue(try b.record().apps.isEmpty)
        let pending = try XCTUnwrap(catalog.artifacts.library().entries.first)
        XCTAssertEqual(pending.state, .removing)
        XCTAssertEqual(pending.pendingAccounts, [a.runtime.id])

        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value
        let applications = model.extensionsCatalog.applications
        let row = try XCTUnwrap(applications.visibleSpec?.rows.first)
        XCTAssertEqual(row.actionTitle, "继续移除")
        XCTAssertTrue(row.actionEnabled)
        XCTAssertFalse(row.detail.contains("退出 Claude Desktop"))
        XCTAssertEqual(model.desktopRow(for: try XCTUnwrap(model.runtime(a.runtime.id)))?.spec.open, .disabled)

        // The settled account still exists on disk but has no runtime in the retry.
        // Re-enumerating it would make the removal fail with busy.
        let resumed = Task.detached { try await a.guest.completeUninstall() }
        defer { resumed.cancel() }
        try await model.store.desktopCatalog.remove(using: [a.runtime])
        try await resumed.value
        XCTAssertTrue(try a.record().apps.isEmpty)
        XCTAssertTrue(try catalog.artifacts.library().entries.isEmpty)
        XCTAssertNil(applications.visibleSpec)
    }

    func testMissingJobClearsDurablePendingAndReleasesGuestLease() async throws {
        let fixture = try Fixture(pending: true)
        defer { fixture.close() }
        let pending = try XCTUnwrap(fixture.record().pending)
        let service = fixture.serve { guest in
            try await guest.handshake()
            let query = try await guest.request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, pending.jobID)
            try await guest.reply(query, ["ok": false, "code": "invalid_request"])
            let lease = pending.jobID
            try await guest.proveMissing(lease: lease)
            let release = try await guest.request("desktop_release")
            XCTAssertEqual(release["lease_id"]?.string, lease)
            try await guest.reply(release, ["lease_id": lease])
            let status = try await guest.request("desktop_status")
            XCTAssertNil(status["job_id"])
            try await guest.reply(status, guest.snapshot())
        }
        let remove = Task { try await fixture.runtime.desktopApps.uninstall() }
        defer { remove.cancel(); service.cancel() }
        try await service.value
        try await remove.value
        XCTAssertNil(try fixture.record().pending)
        XCTAssertTrue(try fixture.record().apps.isEmpty)
        XCTAssertNil(fixture.runtime.operation)
    }

    func testInvalidatedPackageTicketClearsPendingWithoutDispatch() async throws {
        let fixture = try Fixture(installed: true)
        defer { fixture.close() }
        let writer = fixture.writer
        let unblock = DispatchSemaphore(value: 0)
        let service = fixture.serve { guest in
            let lease = try await guest.prepareUninstall()
            let proof = try await guest.request("desktop_status")
            XCTAssertEqual(proof["lease_id"]?.string, lease)
            writer.afterPendingWrites { _ = unblock.wait(timeout: .now() + 3) }
            try await guest.reply(proof, guest.snapshot(installed: true, quiescence: guest.clear(lease)))
            // The next frame is cleanup. Seeing desktop_package here would prove the invalid ticket was used.
            let freeze = try await guest.request("desktop_quiesce")
            XCTAssertEqual(freeze["lease_id"]?.string, lease)
            try await guest.reply(freeze, ["quiescence": guest.clear(lease)])
            let release = try await guest.request("desktop_release")
            XCTAssertEqual(release["lease_id"]?.string, lease)
            try await guest.reply(release, ["lease_id": lease])
        }
        let remove = Task { try await fixture.runtime.desktopApps.uninstall() }
        defer { unblock.signal(); remove.cancel(); service.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while try fixture.record().pending == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(try fixture.record().pending)
        fixture.runtime.desktopApps.permissionChanged()
        unblock.signal()
        try await service.value
        do {
            try await remove.value
            XCTFail("Unloading was cancelled before dispatch")
        } catch { XCTAssertEqual(error as? DesktopGuest.Code, .notAllowed) }
        XCTAssertNil(try fixture.record().pending)
        XCTAssertEqual(try fixture.record().apps.count, 1)
    }

    func testGuestRefusalOutsidePriorWhitelistChecksDiskAndReleasesLease() async throws {
        let fixture = try Fixture(installed: true)
        defer { fixture.close() }
        let service = fixture.serve { guest in
            let lease = try await guest.prepareUninstall()
            let proof = try await guest.request("desktop_status")
            try await guest.reply(proof, guest.snapshot(installed: true, quiescence: guest.clear(lease)))
            let submit = try await guest.request("desktop_package")
            let job = try XCTUnwrap(submit["job_id"]?.string)
            try await guest.reply(submit, ["ok": false, "code": "keyring_unavailable"])
            let query = try await guest.request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, job)
            try await guest.reply(query, ["ok": false, "code": "invalid_request"])
            try await guest.proveMissing(lease: lease, installed: true)
            let release = try await guest.request("desktop_release")
            try await guest.reply(release, ["lease_id": lease])
        }
        let remove = Task { try await fixture.runtime.desktopApps.uninstall() }
        defer { remove.cancel(); service.cancel() }
        try await service.value
        do {
            try await remove.value
            XCTFail("A refused job cannot report success")
        } catch { XCTAssertEqual(error as? DesktopGuest.Code, .keyringUnavailable) }
        XCTAssertNil(try fixture.record().pending)
        XCTAssertEqual(try fixture.record().apps.count, 1)
    }

    func testMissingJobKeepsPendingWhenDpkgStateCannotBeVerified() async throws {
        let fixture = try Fixture(pending: true)
        defer { fixture.close() }
        let original = try fixture.record()
        let lease = try XCTUnwrap(original.pending?.jobID)
        let service = fixture.serve { guest in
            try await guest.handshake()
            let query = try await guest.request("desktop_status")
            try await guest.reply(query, ["ok": false, "code": "invalid_request"])
            try await guest.proveMissing(lease: lease, incomplete: true)
            // Finishing the operation refreshes policy. A lease release before it would
            // arrive as a different operation on this same ordered stream.
            _ = try await guest.request("desktop_policy")
        }
        let remove = Task { try await fixture.runtime.desktopApps.uninstall() }
        defer { remove.cancel(); service.cancel() }
        try await service.value
        do {
            try await remove.value
            XCTFail("A missing journal entry does not prove dpkg is settled")
        } catch { XCTAssertEqual(error as? DesktopAppError, .packageFailed) }
        XCTAssertEqual(try fixture.record(), original)
    }

    func testExpiredQueuedDesktopFrameCannotReachGuest() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let unblock = DispatchSemaphore(value: 0)
        fixture.writer.afterPendingWrites { _ = unblock.wait(timeout: .now() + 2) }
        do {
            _ = try await fixture.channel.desktop(.hello(boot: DesktopGuest.newID(), client: DesktopGuest.newID(), events: []),
                                                  timeout: 0.02)
            XCTFail("The write queue is still blocked")
        } catch {
            // The request deadline expires before it reaches the write queue.
        }
        unblock.signal()
        await withCheckedContinuation { continuation in
            fixture.channel.afterPendingWrites { continuation.resume() }
        }
        let ready = try fixture.peer.withFD { fd in
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            return poll(&item, 1, 0)
        }
        XCTAssertEqual(ready, 0, "The timed-out desktop frame must never reach the guest")
    }

    func testScheduledGrantCannotSupplyOnlineBackupProofWithoutDesktopControl() async throws {
        let f = try Fixture(installed: true)
        defer { f.close() }
        let rt = f.runtime
        try f.record().writeRenumberedLegacy(to: rt.paths.accountDesktopAppsFile(rt.id))
        rt.desktopApps.refreshRegistration()
        try rt.authorizeDesktop(XCTUnwrap(rt.desktopApps.presentation.grant))
        f.ping(capabilities: [], build: AccountDesktopApps.knownLegacyGuestBuilds.first)
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        defer { rt.finishOperation(permit) }
        do {
            try await rt.desktopApps.freezeForBackup(permit)
            XCTFail("A scheduled grant cannot establish disk identity")
        } catch { XCTAssertEqual(error as? DesktopAppError, .stopUnverified) }
        XCTAssertFalse(rt.desktopApps.backupProofStillBound(permit))
    }

    func testDesktopPolicyNeedsMatchingInstalledVersionAndManifest() async throws {
        for scenario in ["match", "version", "manifest", "absent", "incomplete"] {
            let f = try Fixture(installed: true, withModel: true)
            defer { f.close() }
            let rt = f.runtime, guest = f.guest
            let original = try f.record()
            f.ping(capabilities: [DesktopGuest.controlCapability, DesktopGuest.appsCapability], build: nil)
            let hello = try await guest.request("desktop_hello")
            try await guest.reply(hello, ["events": []])
            let status = try await guest.request("desktop_status")
            var reply = guest.snapshot(installed: scenario != "absent", incomplete: scenario == "incomplete")
            for key in ["device", "session", "resource"] { reply[key] = "ready" }
            var entries = try XCTUnwrap(reply["entries"] as? [[String: Any]])
            if scenario == "version" { entries[0]["app_version"] = "2.0" }
            if scenario == "manifest" { entries[0]["manifest_sha256"] = String(repeating: "b", count: 64) }
            reply["entries"] = entries
            try await guest.reply(status, reply)
            let policy = try await guest.request("desktop_policy")
            XCTAssertEqual(policy["allow_launch"]?.bool, scenario == "match", scenario)
            XCTAssertEqual(policy["allow_install"]?.bool, false)
            XCTAssertEqual(try f.record(), original)
            if scenario == "absent" { XCTAssertNil(rt.desktopApps.presentation.installed) }
            if ["version", "manifest", "incomplete"].contains(scenario) {
                let row = try XCTUnwrap(f.model?.desktopRow(for: rt)?.spec)
                XCTAssertEqual(row.open, .disabled)
                XCTAssertNil(row.remedy)
                XCTAssertFalse(row.note?.contains("移除应用后") == true)
                XCTAssertEqual(row.text, scenario == "incomplete" ? "应用安装未完成，暂不可用" : "无法核对已安装的版本")
            }
        }
    }

    func testOnlineExportWithoutDesktopControlOrShareSkipsFreezeForHistoricalAccount() async throws {
        let fixture = try Fixture(registration: false)
        defer { fixture.close() }
        fixture.ping(capabilities: [], build: String(repeating: "b", count: 40))
        try await fixture.exportBackupRoundTrip()
        XCTAssertNil(try DesktopAppRegistration.read(in: fixture.runtime.paths.accountDir(fixture.runtime.id)))
    }

    func testOnlineExportWithoutDesktopControlOrShareSkipsFreezeForAdmittedAccount() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        XCTAssertFalse(try fixture.record().neverAdmitted)
        fixture.ping(capabilities: [], build: String(repeating: "c", count: 40))
        try await fixture.exportBackupRoundTrip()
    }

    func testOnlineExportWithShareButNoDesktopControlStillFailsClosed() async throws {
        let fixture = try Fixture(share: true)
        defer { fixture.close() }
        fixture.ping(capabilities: [], build: AccountDesktopApps.knownLegacyGuestBuilds.first)
        let permit = try XCTUnwrap(fixture.runtime.beginOperation(.exportBackup))
        defer { fixture.runtime.finishOperation(permit) }
        do {
            try await fixture.runtime.desktopApps.freezeForBackup(permit)
            XCTFail("A mounted desktop app share needs a guest quiesce proof")
        } catch { XCTAssertEqual(error as? DesktopAppError, .stopUnverified) }
        XCTAssertFalse(fixture.runtime.desktopApps.backupProofStillBound(permit))
    }

    func testOnlineExportWithDesktopControlStillRequiresClearQuiesce() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let handshake = fixture.serve { try await $0.handshake() }
        try await handshake.value
        let permit = try XCTUnwrap(fixture.runtime.beginOperation(.exportBackup))
        defer { fixture.runtime.finishOperation(permit) }
        let service = Task.detached { [guest = fixture.guest] in
            let freeze = try await guest.request("desktop_quiesce")
            let lease = try XCTUnwrap(freeze["lease_id"]?.string)
            try await guest.reply(freeze, ["quiescence": ["lease_id": lease, "purpose": "backup", "state": "busy"]])
        }
        defer { service.cancel() }
        do {
            try await fixture.runtime.desktopApps.freezeForBackup(permit)
            XCTFail("A busy desktop app must block online export")
        } catch { XCTAssertEqual(error as? DesktopAppError, .stopUnverified) }
        try await service.value
        XCTAssertFalse(fixture.runtime.desktopApps.backupProofStillBound(permit))
    }

    func testLocalBackupFreezeNeverSendsRecoveryFramesAfterGuestGainsDesktopControl() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.ping(capabilities: [], build: nil)
        let permit = try XCTUnwrap(fixture.runtime.beginOperation(.exportBackup))
        defer { fixture.runtime.finishOperation(permit) }
        try await fixture.runtime.desktopApps.freezeForBackup(permit)
        let handshake = fixture.serve { try await $0.handshake() }
        try await handshake.value
        XCTAssertFalse(fixture.runtime.desktopApps.backupProofStillBound(permit))
        do {
            try await fixture.runtime.desktopApps.releaseBackup(permit)
            XCTFail("A local freeze proof that is no longer bound cannot be released as clean")
        } catch { XCTAssertEqual(error as? DesktopAppError, .stopUnverified) }
        let operations = try await fixture.guest.drain()
        XCTAssertFalse(operations.contains("desktop_quiesce"), "\(operations)")
        XCTAssertFalse(operations.contains("desktop_release"), "\(operations)")
        // The local freeze is gone, so a retry has nothing left to release.
        try await fixture.runtime.desktopApps.releaseBackup(permit)
        let retry = try await fixture.guest.drain()
        XCTAssertTrue(retry.isEmpty, "\(retry)")
    }

    /// SU-4: Once desktop control handshake has failed (`context == nil`), `freezeForBackup` must
    /// fail cleanly without setting `backupLeaseID`, so `releaseBackup` never throws `.stopUnverified`
    /// and never forces a running VM to shut down.
    func testFreezeForBackupAfterFailedHandshakeDoesNotSetLeaseOrFailRelease() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        var links: [Link] = []
        defer { for link in links.reversed() { link.close() } }
        for attempt in 1...3 {
            let guest = links.last?.guest ?? fixture.guest
            fixture.ping(capabilities: [DesktopGuest.controlCapability], build: nil)
            let frame = try await guest.request("desktop_hello")
            try await guest.reply(frame, ["ok": false, "code": "stale_generation"])
            if attempt < 3 {
                try await eventually(timeout: .seconds(4)) { !fixture.channel.isConnected }
                links.append(try Link(channel: fixture.channel, generation: attempt + 1, boot: fixture.boot))
            }
        }
        try await eventually { fixture.runtime.desktopApps.handshakeFailed }
        XCTAssertTrue(fixture.runtime.desktopApps.handshakeFailed)
        XCTAssertFalse(fixture.runtime.desktopApps.hasControl)

        let permit = try XCTUnwrap(fixture.runtime.beginOperation(.exportBackup))
        defer { fixture.runtime.finishOperation(permit) }
        do {
            try await fixture.runtime.desktopApps.freezeForBackup(permit)
            XCTFail("freezeForBackup must fail when desktop context is nil")
        } catch {
            XCTAssertEqual(error as? DesktopAppError, .stopUnverified)
        }
        // Critical SU-4 invariant: releaseBackup must succeed without throwing `.stopUnverified`.
        try await fixture.runtime.desktopApps.releaseBackup(permit)
        XCTAssertEqual(fixture.runtime.vmState, .running)
    }

    /// SU-4: When `helloTask` is still in flight, `freezeForBackup` awaits it; if handshake succeeds,
    /// backup quiesce proceeds cleanly.
    func testFreezeForBackupAwaitsInFlightHandshakeBeforeQuiesce() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let service = fixture.serve { guest in
            let hello = try await guest.request("desktop_hello")
            try await Task.sleep(for: .milliseconds(80))
            try await guest.reply(hello, ["events": []])
            let status = try await guest.request("desktop_status")
            try await guest.reply(status, guest.snapshot())
            let freeze = try await guest.request("desktop_quiesce")
            let lease = try XCTUnwrap(freeze["lease_id"]?.string)
            try await guest.reply(freeze, ["quiescence": ["lease_id": lease, "purpose": "backup", "state": "clear"]])
            let release = try await guest.request("desktop_release")
            XCTAssertEqual(release["lease_id"]?.string, lease)
            try await guest.reply(release, ["lease_id": lease])
        }
        defer { service.cancel() }

        let permit = try XCTUnwrap(fixture.runtime.beginOperation(.exportBackup))
        defer { fixture.runtime.finishOperation(permit) }
        try await fixture.runtime.desktopApps.freezeForBackup(permit)
        XCTAssertTrue(fixture.runtime.desktopApps.backupProofStillBound(permit))
        try await fixture.runtime.desktopApps.releaseBackup(permit)
        try await service.value
    }

    /// SU-6: `AccountDesktopApps.uninstall()` on a pre-desktop legacy account lacking `desktop-apps.json`
    /// must not throw `.corruptState` when checking legacy guest bypass or settling an absent app.
    func testUninstallHandlesPreDesktopLegacyAccountWithoutRegistrationFile() async throws {
        let fixture = try Fixture(registration: false)
        defer { fixture.close() }
        let service = fixture.serve { guest in
            try await guest.handshake()
            let status = try await guest.request("desktop_status")
            try await guest.reply(status, guest.snapshot(installed: false))
        }
        defer { service.cancel() }
        try await fixture.runtime.desktopApps.uninstall()
        try await service.value
        let written = try fixture.record()
        XCTAssertTrue(written.apps.isEmpty)
        XCTAssertNil(written.pending)
    }

    private struct Link {
        let fd: Int32
        let peer: PluginSocket
        let guest: Guest

        @MainActor init(channel: GuestChannel, generation: Int = 2, boot: String) throws {
            var fds: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw PluginSocket.Failure.io }
            fd = fds[0]
            peer = try PluginSocket(fds[1])
            channel.adopt(writer: SerialFDWriter(fd: fd, generation: generation))
            guest = Guest(peer: peer, channel: channel, boot: boot)
        }

        @MainActor func close() {
            guest.channel.dropConnection()
            Darwin.close(fd)
            peer.close()
        }
    }

    @MainActor
    struct Fixture {
        let model: AppModel?
        let ownsRoot: Bool
        let runtime: AccountRuntime
        let writer: SerialFDWriter
        let channel: GuestChannel
        let peer: PluginSocket
        let guest: Guest
        let fd: Int32
        let boot = DesktopGuest.newID()

        init(pending: Bool = false, installed: Bool = false, registration writeRegistration: Bool = true,
             share: Bool = false, fixed: Bool = false, withModel: Bool = false, sharedStore: AccountStore? = nil, name: String = "fixture") throws {
            ownsRoot = sharedStore == nil
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-job-\(UUID().uuidString.prefix(12))")
            let store = sharedStore ?? AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
            try store.prepareDirectories()
            let id = try XCTUnwrap(AccountID(name))
            let proxy = AccountConfig.Proxy(mode: "single", proto: "socks5", endpointLabel: "Fixture",
                                            keychainRef: AccountConfig.keychainRef(for: id))
            let config = AccountConfig(id: id, displayName: "Fixture", macAddress: "02:00:00:00:00:01",
                                       cpus: 2, memoryMiB: 6144, network: fixed ? .fixedNode : (withModel ? .hostDirect : .offline),
                                       proxy: fixed ? proxy : nil, machineIdB64: "")
            let directory = store.paths.accountDir(id)
            let configOnDisk = try store.save(config)
            let diskURL = store.paths.disk(id)
            try Data(count: 4096).write(to: diskURL)
            let disk = try DesktopDiskIdentity(disk: diskURL)
            var registration = DesktopAppRegistration(disk: disk, neverAdmitted: false)
            if pending {
                registration.pending = .init(jobID: DesktopGuest.newID(), kind: .install)
            }
            if pending || installed {
                registration.apps = [.init(version: "1.0", digest: String(repeating: "a", count: 64))]
            }
            if writeRegistration { try registration.write(in: directory) }
            let desktopShare = share || withModel ? try DesktopArtifactStore.prepareShare(in: store.paths) : nil
            if fixed || withModel {
                let ledger: [String: Any] = ["version": 1, "serial": 1, "payload_sha256": String(repeating: "a", count: 64),
                                             "issued_at": "2026-01-01T00:00:00Z", "revoked": []]
                try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: ledger),
                                            to: store.paths.appIndexStateFile, mode: 0o600)
            }
            var fds: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw PluginSocket.Failure.io }
            fd = fds[0]
            writer = SerialFDWriter(fd: fd, generation: 1)
            if withModel {
                _ = NSApplication.shared
                let app = try AppModel(paths: store.paths, secrets: MemorySecretStore())
                model = app
                runtime = try XCTUnwrap(app.selected)
                channel = runtime.guest
                channel.adopt(writer: writer)
            } else {
                model = nil
                channel = GuestChannel(writer: writer)
                runtime = AccountRuntime(config: configOnDisk, store: store, guest: channel)
            }
            peer = try PluginSocket(fds[1])
            guest = Guest(peer: peer, channel: channel, boot: boot)
            let vm = runtime.beginStartAttempt(mode: config.network, bootLabel: nil, completion: nil)
            let metadata = fixed || withModel ? try DesktopAppMetadataShare(paths: store.paths, diskID: String(repeating: "b", count: 64)) : nil
            runtime.desktopApps.beginVM(vm, disk: disk, registration: writeRegistration ? registration : nil,
                                        share: desktopShare, metadata: metadata, memoryMiB: 6144)
            runtime.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        }

        func restart() throws {
            let rt = runtime
            let vm = rt.beginStartAttempt(mode: rt.mode, bootLabel: nil, completion: nil)
            let registration = try record()
            rt.desktopApps.beginVM(vm, disk: registration.disk, registration: registration,
                                    share: try DesktopArtifactStore.prepareShare(in: rt.paths),
                                    metadata: try DesktopAppMetadataShare(paths: rt.paths, diskID: String(repeating: "b", count: 64)),
                                    memoryMiB: 6144)
            rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        }

        func record() throws -> DesktopAppRegistration {
            try XCTUnwrap(DesktopAppRegistration.read(in: runtime.paths.accountDir(runtime.id)))
        }

        func ping(capabilities: [String], build: String?) {
            var body: GuestChannel.Body = [
                "guestd_boot_id": .string(boot), "capabilities": .array(capabilities.map { .string($0) })
            ]
            if let build { body["build"] = .string(build) }
            runtime.desktopApps.receivePing(body, vm: runtime.readyVM!)
        }

        func serve(_ body: @escaping @Sendable (Guest) async throws -> Void) -> Task<Void, Error> {
            ping(capabilities: [DesktopGuest.controlCapability], build: nil)
            let guest = guest
            return Task.detached { try await body(guest) }
        }

        /// Without a control-capable peer, no desktop frame may reach the guest at any step.
        func exportBackupRoundTrip() async throws {
            let permit = try XCTUnwrap(runtime.beginOperation(.exportBackup))
            defer { runtime.finishOperation(permit) }
            try await runtime.desktopApps.freezeForBackup(permit)
            XCTAssertTrue(runtime.desktopApps.backupProofStillBound(permit))
            try await runtime.desktopApps.revalidateBackup(permit)
            try await runtime.desktopApps.releaseBackup(permit)
            XCTAssertFalse(runtime.desktopApps.backupProofStillBound(permit))
            let pending = try peer.withFD { fd in
                var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                return poll(&item, 1, 0)
            }
            XCTAssertEqual(pending, 0)
        }

        func close() {
            model?.shutdownControl()
            runtime.teardown(error: nil)
            Darwin.close(fd)
            peer.close()
            if ownsRoot { try? FileManager.default.removeItem(at: runtime.paths.root) }
        }
    }

    actor Guest {
        let reader: PluginSocketReader
        let channel: GuestChannel
        let boot: String

        init(peer: PluginSocket, channel: GuestChannel, boot: String) {
            reader = PluginSocketReader(peer)
            self.channel = channel
            self.boot = boot
        }

        func state(_ policy: [String: SendableJSON], window: String?, stoppedInstance: String? = nil,
                   installed: Bool = true) async throws {
            var body = snapshot(installed: installed, window: window)
            if let stoppedInstance, var entries = body["entries"] as? [[String: Any]] {
                entries[0]["instance_id"] = stoppedInstance
                body["entries"] = entries
            }
            body.removeValue(forKey: "focus")
            for field in ["device", "session", "resource"] { body[field] = "ready" }
            body["event"] = "desktop_state"
            body["guestd_boot_id"] = boot
            body["client_session_id"] = try XCTUnwrap(policy["client_session_id"]?.string)
            body["session_generation"] = 1
            body["policy_generation"] = try XCTUnwrap(policy["policy_generation"]?.uint64)
            await channel.handle(try JSONSerialization.data(withJSONObject: body))
        }

        func handshake(installed: Bool = false, window: String? = nil) async throws {
            let hello = try await request("desktop_hello")
            try await reply(hello, ["events": []])
            let status = try await request("desktop_status")
            XCTAssertNil(status["job_id"])
            try await reply(status, snapshot(installed: installed, window: window))
        }

        func prepareUninstall() async throws -> String {
            try await handshake(installed: true)
            return try await freezeForUninstall()
        }

        func freezeForUninstall() async throws -> String {
            let status = try await request("desktop_status")
            try await reply(status, snapshot(installed: true))
            let freeze = try await request("desktop_quiesce")
            let lease = try XCTUnwrap(freeze["lease_id"]?.string)
            try await reply(freeze, ["quiescence": clear(lease)])
            return lease
        }

        func completeUninstall() async throws {
            let lease = try await freezeForUninstall()
            let proof = try await request("desktop_status")
            try await reply(proof, snapshot(installed: true, quiescence: clear(lease)))
            let submit = try await request("desktop_package")
            XCTAssertEqual(submit["kind"]?.string, "uninstall")
            let job = ["job_id": lease, "app_id": DesktopGuest.appID, "kind": "uninstall", "state": "succeeded"]
            try await reply(submit, ["job": job])
            let query = try await request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, lease)
            var result = snapshot()
            result["job"] = job
            try await reply(query, result)
            try await release(lease)
        }

        func release(_ lease: String) async throws {
            let freeze = try await request("desktop_quiesce")
            try await reply(freeze, ["quiescence": clear(lease)])
            let release = try await request("desktop_release")
            try await reply(release, ["lease_id": lease])
        }

        func proveMissing(lease: String, installed: Bool = false, incomplete: Bool = false) async throws {
            let refreshed = try await request("desktop_status")
            XCTAssertNil(refreshed["job_id"])
            try await reply(refreshed, snapshot(installed: installed))
            let freeze = try await request("desktop_quiesce")
            XCTAssertEqual(freeze["lease_id"]?.string, lease)
            try await reply(freeze, ["quiescence": clear(lease)])
            let proof = try await request("desktop_status")
            XCTAssertEqual(proof["lease_id"]?.string, lease)
            try await reply(proof, snapshot(installed: installed, incomplete: incomplete, quiescence: clear(lease)))
        }

        /// Every frame the host has sent so far, answering policy frames so none stays pending.
        func drain() async throws -> [String] {
            var operations: [String] = []
            while true {
                let deadline = ContinuousClock.now.advanced(by: .milliseconds(200))
                guard let bytes = try? reader.line(limit: DesktopGuest.maxFrame, by: deadline, exact: true) else {
                    return operations
                }
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                let request = object.mapValues(SendableJSON.init)
                let op = try XCTUnwrap(request["op"]?.string)
                operations.append(op)
                if op == "desktop_policy" {
                    try await reply(request, ["policy_generation": try XCTUnwrap(request["policy_generation"]?.uint64)])
                }
            }
        }

        func request(_ op: String, timeout: Duration = .seconds(2),
                     allowPolicy: Bool = true, acknowledgePolicy: Bool = true) async throws -> [String: SendableJSON] {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while true {
                let bytes = try reader.line(limit: DesktopGuest.maxFrame, by: deadline, exact: true)
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                let actual = object["op"] as? String
                let request = object.mapValues(SendableJSON.init)
                if actual == "desktop_policy" {
                    XCTAssertTrue(allowPolicy, "Unexpected policy while waiting for \(op)")
                    if !acknowledgePolicy && op == actual { return request }
                    try await reply(request, ["policy_generation": try XCTUnwrap(request["policy_generation"]?.uint64)])
                    if op == actual { return request }
                    continue
                }
                guard actual == op else {
                    XCTFail("Expected \(op), received \(actual ?? "no operation")")
                    throw DesktopGuest.Code.invalidRequest
                }
                return request
            }
        }

        func reply(_ request: [String: SendableJSON], _ payload: [String: Any]) async throws {
            var fields: [String: Any] = [
                "id": try XCTUnwrap(request["id"]?.string), "ok": true, "guestd_boot_id": boot,
                "client_session_id": try XCTUnwrap(request["client_session_id"]?.string), "session_generation": 1
            ]
            fields.merge(payload) { _, value in value }
            let bytes = try JSONSerialization.data(withJSONObject: fields)
            await channel.handle(bytes)
        }

        nonisolated func clear(_ lease: String) -> [String: String] {
            ["lease_id": lease, "purpose": "package", "state": "clear"]
        }

        nonisolated func snapshot(installed: Bool = false, incomplete: Bool = false,
                                  quiescence: [String: String]? = nil, window: String? = nil) -> [String: Any] {
            var entry: [String: Any] = ["app_id": DesktopGuest.appID, "run_state": "stopped", "has_window": false]
            if let window {
                entry["run_state"] = "running"
                entry["has_window"] = true
                entry["instance_id"] = window
            }
            entry["install_state"] = incomplete ? "incomplete" : (installed ? "installed" : "absent")
            if installed && !incomplete {
                entry["app_version"] = "1.0"
                entry["manifest_sha256"] = String(repeating: "a", count: 64)
            }
            var result: [String: Any] = [
                "device": "missing", "session": "legacy", "resource": "unverified",
                "policy_generation": 0, "focus": ["target": "none"],
                "entries": [entry]
            ]
            if let quiescence { result["quiescence"] = quiescence }
            if window != nil {
                for field in ["device", "session", "resource"] { result[field] = "ready" }
            }
            return result
        }
    }
}

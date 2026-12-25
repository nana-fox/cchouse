import CCHCore
import Combine
import Darwin
import XCTest
@testable import CCHouseKit

@MainActor
final class DesktopOpenWaitTests: XCTestCase {
    private typealias Fixture = DesktopPackageRecoveryTests.Fixture
    private let capabilities = [DesktopGuest.controlCapability, DesktopGuest.appsCapability]

    /// The timer starts only after subscription. Finishing the stream fires it without sleeping.
    private func start(_ f: Fixture) async throws -> AsyncStream<Void>.Continuation {
        let model = try XCTUnwrap(f.model)
        let started = expectation(description: "waiting for desktop")
        let (ticks, timer) = AsyncStream<Void>.makeStream()
        let earliest = ContinuousClock.now + .seconds(20)
        model.openDesktop(f.runtime, replacing: nil) { deadline in
            XCTAssertGreaterThanOrEqual(deadline, earliest)
            XCTAssertLessThanOrEqual(deadline, ContinuousClock.now + .seconds(20))
            started.fulfill()
            for await _ in ticks {}
        }
        await fulfillment(of: [started], timeout: 3)
        return timer
    }

    private func expectFailure(_ f: Fixture) async throws {
        let model = try XCTUnwrap(f.model), key = ObjectIdentifier(f.runtime)
        let failed = expectation(description: "open refused")
        let observation = model.$desktopActions.first { $0[key]?.failure == .open }.sink { _ in failed.fulfill() }
        defer { observation.cancel() }
        await fulfillment(of: [failed], timeout: 3)
    }

    private func makeReady(_ f: Fixture) async throws {
        f.ping(capabilities: capabilities, build: nil)
        try await f.guest.handshake(installed: true, window: DesktopGuest.newID())
        _ = try await f.guest.request("desktop_policy")
        XCTAssertTrue(f.runtime.desktopApps.hasControl)
        XCTAssertEqual(f.runtime.desktopAppProjection.admission, .available)
    }

    private func assertNoOpen(_ f: Fixture) async throws {
        let traffic = try await f.guest.drain()
        XCTAssertTrue(traffic.allSatisfy { $0 == "desktop_policy" }, "\(traffic)")
    }

    func testOperationStartingAndFinishingInOneTurnInvalidatesOpen() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime
        model.openDesktop(rt, replacing: nil)
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        XCTAssertEqual(model.desktopActions[ObjectIdentifier(rt)]?.work, .opening)
        rt.desktopAppProjection.admission = .busy // a wake is already en route
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        rt.finishOperation(permit)
        XCTAssertNil(rt.lifecycleRefusal)
        try await expectFailure(f)
    }

    func testUpgradeWaitsForKeyringReadinessOrDeadline() async throws {
        for recovers in [true, false] {
            let f = try Fixture(installed: true, withModel: true)
            defer { f.close() }
            let model = try XCTUnwrap(f.model), rt = f.runtime, vm = try XCTUnwrap(rt.readyVM)
            f.ping(capabilities: capabilities, build: nil)
            let hello = try await f.guest.request("desktop_hello")
            try await f.guest.reply(hello, ["events": ["desktop_state"]])
            let query = try await f.guest.request("desktop_status")
            var state = f.guest.snapshot(installed: true)
            state["device"] = "ready"
            state["resource"] = "ready"
            state["session"] = "keyring_unavailable"
            try await f.guest.reply(query, state)
            let policy = try await f.guest.request("desktop_policy")
            XCTAssertEqual(rt.desktopAppProjection.guest?.session, .keyringUnavailable)
            XCTAssertEqual(rt.desktopAppProjection.admission, .unavailable)

            let action = DesktopAppAction(work: .upgrading)
            model.desktopActions[ObjectIdentifier(rt)] = action
            let client = try XCTUnwrap(hello["client_session_id"]?.string)
            let generation = try XCTUnwrap(policy["policy_generation"]?.uint64)
            var event = state
            event.removeValue(forKey: "focus")
            event["event"] = "desktop_state"
            event["guestd_boot_id"] = f.boot
            event["client_session_id"] = client
            event["session_generation"] = 1
            event["policy_generation"] = generation
            event["session"] = "ready"
            let ready = try JSONSerialization.data(withJSONObject: event)
            do {
                try await model.waitForDesktopOpen(rt, vm: vm, action: action.id, until: .now + .seconds(3)) {
                    guard recovers else { return } // Fire the deadline without a readiness signal.
                    rt.guest.handle(ready)
                    try? await Task.sleep(until: $0, clock: .continuous)
                }
                XCTAssertTrue(recovers)
                XCTAssertEqual(rt.desktopAppProjection.admission, .available)
            } catch DesktopGuest.Code.notAllowed {
                XCTAssertFalse(recovers)
            }
        }
    }

    func testReadyBeforeAndAfterSubscriptionWithoutCatalogRefresh() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime, vm = try XCTUnwrap(rt.readyVM)
        let action = DesktopAppAction(work: .opening)
        model.desktopActions[ObjectIdentifier(rt)] = action
        let started = expectation(description: "subscribed")
        let wait = Task {
            try await model.waitForDesktopOpen(rt, vm: vm, action: action.id, until: .now + .seconds(5)) {
                started.fulfill()
                try? await Task.sleep(until: $0, clock: .continuous)
            }
        }
        await fulfillment(of: [started], timeout: 3)
        // Unrelated publications must not re-read a temporarily blocked account.
        let marker = rt.paths.accountDir(rt.id).appendingPathComponent(".reset-new")
        try Data().write(to: marker)
        rt.lastError = "unrelated"
        rt.desktopAppProjection.fetching.toggle()
        model.desktopActions[ObjectIdentifier(model)] = .init(work: .opening)
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        try FileManager.default.removeItem(at: marker)
        try await makeReady(f)
        try await wait.value
        try await model.waitForDesktopOpen(rt, vm: vm, action: action.id, until: .now + .seconds(5)) { _ in
            XCTFail("Already ready")
        }
        do {
            try await model.waitForDesktopOpen(rt, vm: vm, action: action.id, until: .now) { _ in
                XCTFail("Already expired")
            }
            XCTFail("Readiness cannot override the deadline")
        } catch DesktopGuest.Code.notAllowed {}
    }

    func testDiskRefusalAtReadinessPreventsOpenEvenAfterMarkerRemoved() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let timer = try await start(f)
        defer { timer.finish() }
        let rt = f.runtime, marker = rt.paths.accountDir(rt.id).appendingPathComponent(".reset-new")
        try Data().write(to: marker)
        XCTAssertNotNil(rt.lifecycleRefusal)
        try await makeReady(f)
        try await expectFailure(f)
        try FileManager.default.removeItem(at: marker)
        XCTAssertNil(rt.lifecycleRefusal)
        rt.desktopAppProjection.admission = .busy
        rt.desktopAppProjection.admission = .available
        try await assertNoOpen(f)
        XCTAssertEqual(f.model?.desktopActions[ObjectIdentifier(rt)]?.failure, .open)
    }

    func testTimeoutWithoutEventsDoesNotReplayOnLateReadiness() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let timer = try await start(f)
        let model = try XCTUnwrap(f.model), key = ObjectIdentifier(f.runtime)
        let original = try XCTUnwrap(model.desktopActions[key]?.id)
        model.openDesktop(f.runtime, replacing: nil)
        XCTAssertEqual(model.desktopActions[key]?.id, original)
        timer.finish()
        try await expectFailure(f)
        try await makeReady(f)
        try await assertNoOpen(f)
        XCTAssertEqual(model.desktopActions[key]?.failure, .open)
    }

    func testLegacyPingWithoutProjectionChangeStopsWaiting() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let timer = try await start(f)
        defer { timer.finish() }
        let rt = f.runtime, before = rt.desktopAppProjection
        rt.confirmGuestPing(for: try XCTUnwrap(rt.readyVM), body: [
            "guestd_boot_id": .string(f.boot), "capabilities": .array([])
        ])
        XCTAssertEqual(rt.desktopAppProjection, before)
        XCTAssertTrue(rt.desktopApps.legacy)
        try await expectFailure(f)
        try await assertNoOpen(f)
    }

    func testReplacedActionAndVMNeverInheritOpen() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime, key = ObjectIdentifier(rt)
        let original = try await start(f)
        model.desktopActions[key] = nil
        let replacement = try await start(f)
        let current = try XCTUnwrap(model.desktopActions[key]?.id)
        original.finish()
        let vm = try XCTUnwrap(rt.readyVM)
        XCTAssertEqual(model.desktopActions[key]?.id, current)
        rt.teardown(error: nil)
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw PluginSocket.Failure.io }
        let peer = try PluginSocket(sockets[1])
        defer { f.channel.dropConnection(); Darwin.close(sockets[0]); peer.close() }
        f.channel.adopt(writer: SerialFDWriter(fd: sockets[0], generation: 2))
        let guest = DesktopPackageRecoveryTests.Guest(peer: peer, channel: f.channel, boot: f.boot)
        try f.restart()
        XCTAssertNotEqual(rt.readyVM, vm)
        f.ping(capabilities: capabilities, build: nil)
        try await guest.handshake(installed: true, window: DesktopGuest.newID())
        _ = try await guest.request("desktop_policy")
        XCTAssertTrue(rt.desktopApps.hasControl)
        let traffic = try await guest.drain()
        XCTAssertTrue(traffic.allSatisfy { $0 == "desktop_policy" }, "\(traffic)")
        replacement.finish()
        XCTAssertNil(model.desktopActions[key])
    }

    func testClosingAdmissionEndsWaitWithoutAChangedProjection() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let timer = try await start(f)
        defer { timer.finish() }
        f.runtime.desktopAppProjection.admission = .offline
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        let before = f.runtime.desktopAppProjection
        f.runtime.closeAdmission()
        XCTAssertEqual(f.runtime.desktopAppProjection, before)
        try await expectFailure(f)
    }

    func testCancellationWhileSuspendedDisarmsTimer() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime, vm = try XCTUnwrap(rt.readyVM)
        let action = DesktopAppAction(work: .opening)
        model.desktopActions[ObjectIdentifier(rt)] = action
        let started = expectation(description: "subscribed"), cancelled = expectation(description: "disarmed")
        let wait = Task {
            try await model.waitForDesktopOpen(rt, vm: vm, action: action.id, until: .now + .seconds(20)) {
                started.fulfill()
                try? await Task.sleep(until: $0, clock: .continuous)
                if Task.isCancelled { cancelled.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 3)
        wait.cancel()
        do {
            try await wait.value
            XCTFail("Cancelled wait succeeded")
        } catch is CancellationError {}
        await fulfillment(of: [cancelled], timeout: 3)
    }

    func testFailedHandshakeReleasesOpenBeforeManualRecovery() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let timer = try await start(f)
        defer { timer.finish() }
        let model = try XCTUnwrap(f.model), rt = f.runtime, key = ObjectIdentifier(rt)
        f.ping(capabilities: capabilities, build: nil)
        let hello = try await f.guest.request("desktop_hello")
        try await f.guest.reply(hello, ["events": []])
        for _ in 0..<3 {
            let query = try await f.guest.request("desktop_status", timeout: .seconds(5))
            try await f.guest.reply(query, ["ok": false, "code": "invalid_request"])
        }
        let cleared = expectation(description: "failed handshake cleared the action")
        let observation = model.$desktopActions.first { $0[key] == nil }.sink { _ in cleared.fulfill() }
        defer { observation.cancel() }
        await fulfillment(of: [cleared], timeout: 3)
        XCTAssertTrue(rt.desktopApps.handshakeFailed)
        model.requestDesktopOpen(rt)
        let retry = try await f.guest.request("desktop_status")
        try await f.guest.reply(retry, f.guest.snapshot(installed: true, window: DesktopGuest.newID()))
        _ = try await f.guest.request("desktop_policy")
        XCTAssertTrue(rt.desktopApps.hasControl)
        XCTAssertNil(model.desktopActions[key])
        try await assertNoOpen(f)
    }
}

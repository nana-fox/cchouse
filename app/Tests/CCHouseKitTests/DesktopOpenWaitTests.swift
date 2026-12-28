import CCHCore
import Combine
import XCTest
@testable import CCHouseKit

@MainActor
final class DesktopOpenWaitTests: XCTestCase {
    private typealias Fixture = DesktopPackageRecoveryTests.Fixture
    private typealias Link = DesktopPackageRecoveryTests.Link
    private let capabilities = [DesktopGuest.controlCapability, DesktopGuest.appsCapability]

    /// The timer starts only after subscription. Finishing the stream fires it without sleeping.
    private func start(_ f: Fixture) async throws -> AsyncStream<Void>.Continuation {
        let model = try XCTUnwrap(f.model)
        model.store.desktopCatalog.artifacts = DesktopArtifactStore(
            paths: f.runtime.paths, https: PluginHTTPS(testProtocol: DesktopPackageRecoveryTests.OfflineURLProtocol.self)
        )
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

    private func assertNoOpen(_ f: Fixture, on link: Link? = nil) async throws {
        let traffic = try await (link?.guest ?? f.guest).drain()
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

    private func keyringHandshake(_ f: Fixture, on link: Link? = nil) async throws -> Data {
        let rt = f.runtime, guest = link?.guest ?? f.guest
        f.ping(capabilities: capabilities, build: nil)
        let hello = try await guest.request("desktop_hello")
        try await guest.reply(hello, ["events": ["desktop_state"]])
        let query = try await guest.request("desktop_status")
        var state = guest.snapshot(installed: true)
        state["device"] = "ready"
        state["resource"] = "ready"
        state["session"] = "keyring_unavailable"
        try await guest.reply(query, state)
        let policy = try await guest.request("desktop_policy")
        XCTAssertEqual(rt.desktopAppProjection.guest?.session, .keyringUnavailable)
        XCTAssertEqual(rt.desktopAppProjection.admission, .unavailable)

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
        return try JSONSerialization.data(withJSONObject: event)
    }

    func testOpenWaitsForKeyringThenLaunchesOnce() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime
        let timer = try await start(f)
        defer { timer.finish() }
        let ready = try await keyringHandshake(f)
        try await assertNoOpen(f)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.text, "正在打开…")
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.open, .progress)
        try await completeOpenOnce(f, ready: ready)
    }

    private func completeOpenOnce(_ f: Fixture, ready: Data, on link: Link? = nil) async throws {
        let model = try XCTUnwrap(f.model), rt = f.runtime, key = ObjectIdentifier(rt)
        let guest = link?.guest ?? f.guest
        rt.guest.handle(ready)
        let query = try await guest.request("desktop_status")
        var state = guest.snapshot(installed: true)
        for field in ["device", "resource", "session"] { state[field] = "ready" }
        try await guest.reply(query, state)
        let launch = try await guest.request("desktop_launch")
        try await guest.reply(launch, ["instance_id": DesktopGuest.newID(), "state": "running"])
        let completed = expectation(description: "open succeeded")
        let observation = model.$desktopActions.first { $0[key] == nil }.sink { _ in completed.fulfill() }
        defer { observation.cancel() }
        await fulfillment(of: [completed], timeout: 3)
        try await assertNoOpen(f, on: link)
    }

    func testOpenKeyringDeadlineExplainsRecoveryWithoutLateLaunch() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime, key = ObjectIdentifier(rt)
        let timer = try await start(f)
        let ready = try await keyringHandshake(f)
        try await assertNoOpen(f)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.text, "正在打开…")
        timer.finish()
        let failed = expectation(description: "keyring timeout")
        let observation = model.$desktopActions.first { $0[key]?.failure != nil }.sink { _ in failed.fulfill() }
        defer { observation.cancel() }
        await fulfillment(of: [failed], timeout: 3)
        let spec = try XCTUnwrap(model.desktopRow(for: rt)?.spec)
        XCTAssertEqual(spec.text, "登录钥匙环不可用，请重启环境后重试")
        XCTAssertEqual(spec.remedy, .restart)
        XCTAssertEqual(spec.open, .disabled)
        try await assertNoOpen(f)
        rt.guest.handle(ready)
        XCTAssertEqual(rt.desktopAppProjection.admission, .available)
        try await assertNoOpen(f)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.text, "等待登录钥匙环超时，请重新打开")
    }

    func testSwitchingAccountCancelsKeyringWait() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), key = ObjectIdentifier(f.runtime)
        let timer = try await start(f)
        defer { timer.finish() }
        let ready = try await keyringHandshake(f)
        model.selectedID = nil
        model.selectedID = f.runtime.id
        let cancelled = expectation(description: "wait cancelled before deadline")
        let observation = model.$desktopActions.first { $0[key] == nil }.sink { _ in cancelled.fulfill() }
        defer { observation.cancel() }
        await fulfillment(of: [cancelled], timeout: 3)
        f.runtime.guest.handle(ready)
        try await assertNoOpen(f)
    }

    func testRevocationDuringKeyringWaitPreventsLaunch() async throws {
        let f = try Fixture(installed: true, withModel: true)
        defer { f.close() }
        let rt = f.runtime
        let timer = try await start(f)
        defer { timer.finish() }
        let ready = try await keyringHandshake(f)
        try await assertNoOpen(f)
        let ledger: [String: Any] = [
            "version": 1, "serial": 2, "payload_sha256": String(repeating: "a", count: 64),
            "issued_at": "2026-01-01T00:00:00Z", "revoked": [["id": DesktopGuest.appID, "version": "1.0"]]
        ]
        try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: ledger),
                                    to: rt.paths.appIndexStateFile, mode: 0o600)
        rt.store.desktopCatalog.reload()
        rt.desktopApps.catalogChanged()
        rt.guest.handle(ready)
        XCTAssertEqual(rt.desktopAppProjection.admission, .revoked)
        let query = try await f.guest.request("desktop_status")
        var state = f.guest.snapshot(installed: true)
        for field in ["device", "resource", "session"] { state[field] = "ready" }
        try await f.guest.reply(query, state)
        try await expectFailure(f)
        XCTAssertEqual(f.model?.desktopRow(for: rt)?.spec.text, "此版本已停用")
        try await assertNoOpen(f)
    }

    func testReconnectDuringWaitRequiresFreshReadinessWithinOriginalDeadline() async throws {
        for recovers in [false, true] {
            let f = try Fixture(installed: true, withModel: true)
            defer { f.close() }
            let model = try XCTUnwrap(f.model), key = ObjectIdentifier(f.runtime)
            let timer = try await start(f)
            defer { timer.finish() }
            let stale = try await keyringHandshake(f)
            try await assertNoOpen(f)
            f.channel.dropConnection()
            let link = try Link(channel: f.channel, boot: f.boot)
            defer { link.close() }
            let fresh = try await keyringHandshake(f, on: link)
            f.channel.handle(stale)
            try await assertNoOpen(f, on: link)
            XCTAssertEqual(f.runtime.desktopAppProjection.guest?.session, .keyringUnavailable)
            XCTAssertEqual(model.desktopActions[key]?.work, .opening)
            if recovers {
                try await completeOpenOnce(f, ready: fresh, on: link)
            } else {
                timer.finish()
                let expired = expectation(description: "original deadline")
                let observation = model.$desktopActions.first { $0[key]?.work == nil }.sink { _ in expired.fulfill() }
                defer { observation.cancel() }
                await fulfillment(of: [expired], timeout: 3)
                XCTAssertEqual(model.desktopActions[key]?.failure, .keyringTimeout)
                f.channel.handle(fresh)
                try await assertNoOpen(f, on: link)
            }
        }
    }

    func testUpgradeWaitsForKeyringReadinessOrDeadline() async throws {
        for recovers in [true, false] {
            let f = try Fixture(installed: true, withModel: true)
            defer { f.close() }
            let model = try XCTUnwrap(f.model), rt = f.runtime, vm = try XCTUnwrap(rt.readyVM)
            let ready = try await keyringHandshake(f)
            let action = DesktopAppAction(work: .upgrading)
            model.desktopActions[ObjectIdentifier(rt)] = action
            do {
                try await model.desktopCoordinator.waitForDesktopOpen(rt, vm: vm, action: action.id, until: .now + .seconds(3)) {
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
            try await model.desktopCoordinator.waitForDesktopOpen(rt, vm: vm, action: action.id, until: .now + .seconds(5)) {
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
        try await model.desktopCoordinator.waitForDesktopOpen(rt, vm: vm, action: action.id, until: .now + .seconds(5)) { _ in
            XCTFail("Already ready")
        }
        do {
            try await model.desktopCoordinator.waitForDesktopOpen(rt, vm: vm, action: action.id, until: .now) { _ in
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
        _ = try await keyringHandshake(f)
        try await assertNoOpen(f)
        let current = try XCTUnwrap(model.desktopActions[key]?.id)
        original.finish()
        let vm = try XCTUnwrap(rt.readyVM)
        XCTAssertEqual(model.desktopActions[key]?.id, current)
        rt.teardown(error: nil)
        let link = try Link(channel: f.channel, boot: f.boot)
        defer { link.close() }
        let guest = link.guest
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
            try await model.desktopCoordinator.waitForDesktopOpen(rt, vm: vm, action: action.id, until: .now + .seconds(20)) {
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

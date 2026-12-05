import CCHCore
import Darwin
import XCTest
@testable import CCHouseKit

/// #122: an Xray exit must reach revocation (`onUnexpectedExit` → `gateway.pause()`) without waiting
/// for the diagnostics drain, and the drain must still finish the log.
final class XrayRevocationTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cch-xray-revoke-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private var logURL: URL { dir.appendingPathComponent("xray.log") }

    /// A stand-in child running `script` under /bin/sh.
    private func child(_ script: String) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        return p
    }

    private func log() -> String { (try? String(contentsOf: logURL, encoding: .utf8)) ?? "" }

    private func inode() -> ino_t? {
        var st = stat()
        return lstat(logURL.path, &st) == 0 ? st.st_ino : nil
    }

    private func waitForLog(_ needle: String, timeout: TimeInterval = 4) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if log().contains(needle) { return true }
            usleep(10_000)
        }
        return false
    }

    /// The backgrounded `sleep` inherits the output pipe's write end, so the drain cannot see EOF and
    /// waits out its full 1 s. Revocation must not sit behind it (before the fix: ~1000 ms).
    func testUnexpectedExitRevokesBeforeDiagnosticsDrain() throws {
        let xray = XraySupervisor(logURL: logURL)
        let fired = expectation(description: "onUnexpectedExit")
        let lock = NSLock()
        var status: Int32?
        var firedAt: ContinuousClock.Instant?
        xray.onUnexpectedExit = { code in
            lock.withLock { status = code; firedAt = .now }
            fired.fulfill()
        }
        let launched = ContinuousClock.now
        try xray.launch(child("echo 'failed to dial upstream'; sleep 2 & exit 7"), config: Data())
        wait(for: [fired], timeout: 3)
        let latency = try XCTUnwrap(lock.withLock { firedAt }) - launched
        print("XrayRevocationTests: xray exit → onUnexpectedExit took \(latency)")
        XCTAssertEqual(lock.withLock { status }, 7)
        XCTAssertLessThan(latency, .milliseconds(250), "revocation waited for the diagnostics drain")
        XCTAssertFalse(xray.isRunning)

        // The drain still completes afterwards: output before the exit and the exit line are both kept.
        XCTAssertTrue(waitForLog("xray: 已退出 (status 7)"), log())
        XCTAssertTrue(log().contains("xray: 连接上游失败"), log())
        XCTAssertEqual(xray.diagnostics, ["连接上游失败"])
    }

    /// The child dies while launch is still handing it over (after run(), before launch returns). The
    /// hook holds launch until the callback arrives, so a dropped exit fails deterministically.
    func testExitDuringLaunchHandoffIsReported() throws {
        let xray = XraySupervisor(logURL: logURL)
        let reported = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var status: Int32?
        xray.onUnexpectedExit = { code in
            lock.withLock { status = code }
            reported.signal()
        }
        var duringLaunch: DispatchTimeoutResult?
        xray.launchHandoffHook = { duringLaunch = reported.wait(timeout: .now() + 3) }
        try xray.launch(child("exit 7"), config: Data())
        XCTAssertEqual(duringLaunch, .success, "an exit during launch was not reported")
        XCTAssertEqual(lock.withLock { status }, 7)
        XCTAssertFalse(xray.isRunning)
        XCTAssertTrue(waitForLog("xray: 已退出 (status 7)"), log())
    }

    /// `stop()` inside the same handoff window takes the child first: no callback, nothing left running.
    func testStopDuringLaunchHandoffSuppressesCallback() throws {
        let xray = XraySupervisor(logURL: logURL)
        let fired = expectation(description: "no onUnexpectedExit after stop()")
        fired.isInverted = true
        xray.onUnexpectedExit = { _ in fired.fulfill() }
        xray.launchHandoffHook = { [unowned xray] in xray.stop() }
        try xray.launch(child("exec sleep 30"), config: Data())
        XCTAssertFalse(xray.isRunning)
        wait(for: [fired], timeout: 1.5)
        XCTAssertTrue(waitForLog("xray: 已退出 (status \(SIGTERM))"), log())
    }

    /// `stop()` takes the child first (`mine` guard): no revocation callback, yet the log is finished.
    func testStopSuppressesCallbackAndStillFinishesLog() throws {
        let xray = XraySupervisor(logURL: logURL)
        let fired = expectation(description: "no onUnexpectedExit after stop()")
        fired.isInverted = true
        xray.onUnexpectedExit = { _ in fired.fulfill() }
        try xray.launch(child("echo 'failed to dial upstream'; sleep 2 & exec sleep 30"), config: Data())
        XCTAssertTrue(waitForLog("xray: 连接上游失败"), log())
        xray.stop()
        XCTAssertFalse(xray.isRunning)
        wait(for: [fired], timeout: 1.5)
        XCTAssertTrue(waitForLog("xray: 已退出 (status \(SIGTERM))"), log())
    }

    /// A restart right after an unexpected exit (manual retry) replaces the log only after the previous
    /// child's drain wrote its exit line: the old inode already holds it when launch returns.
    func testRelaunchReplacesLogOnlyAfterPreviousExitLine() throws {
        let xray = XraySupervisor(logURL: logURL)
        let fired = expectation(description: "onUnexpectedExit")
        xray.onUnexpectedExit = { _ in fired.fulfill() }
        try xray.launch(child("sleep 2 & exit 9"), config: Data())
        wait(for: [fired], timeout: 3)
        let before = inode()
        let old = try FileHandle(forReadingFrom: logURL) // the first child's log, even once replaced
        defer { try? old.close() }
        xray.onUnexpectedExit = nil
        try xray.launch(child("exec sleep 30"), config: Data())
        defer { xray.stop() }
        XCTAssertNotEqual(inode(), before, "a finished previous log is replaced")
        let first = String(decoding: try old.readToEnd() ?? Data(), as: UTF8.self)
        XCTAssertTrue(first.contains("xray: 已退出 (status 9)"), first)
    }

    /// The previous termination handler is still busy past the 1.5 s wait (here: a slow callback). The
    /// relaunch must not replace the file; the late exit line and the new child's lines share it.
    func testRelaunchAfterWaitTimeoutKeepsPreviousLog() throws {
        let xray = XraySupervisor(logURL: logURL)
        let fired = expectation(description: "onUnexpectedExit")
        xray.onUnexpectedExit = { _ in
            fired.fulfill()
            Thread.sleep(forTimeInterval: 2.5)
        }
        try xray.launch(child("exit 9"), config: Data())
        wait(for: [fired], timeout: 3)
        let before = try XCTUnwrap(inode())
        xray.onUnexpectedExit = nil
        let started = ContinuousClock.now
        try xray.launch(child("echo 'failed to dial upstream'; exec sleep 30"), config: Data())
        defer { xray.stop() }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(1400), "launch did not wait")
        XCTAssertEqual(inode(), before, "log replaced while the previous exit line was pending")
        XCTAssertTrue(waitForLog("xray: 已退出 (status 9)"), log())
        XCTAssertTrue(waitForLog("xray: 连接上游失败"), log())
        XCTAssertEqual(inode(), before)
    }
}

/// Probe for #122 item 2. In production a host path change goes NWPathMonitor queue →
/// `DispatchQueue.main.async` → `HostNetworkWatcher.observe` → `AccountRuntime.hostNetworkInvalidated`,
/// which advances the NetGate generation (revoking the old authorization) and only then queues
/// `gateway.pause()` asynchronously on the gateway queue. The probe's end point is that NetGate
/// generation change; the fixture has no gateway, so `pause()` itself is not timed. The monitor's
/// handler cannot be injected, so the probe posts to the main queue the same way itself.
@MainActor
final class HostRevocationMainActorProbeTests: XCTestCase {
    private func fixture() throws -> (AccountRuntime, NetGate, AccountStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-xray-probe-\(UUID().uuidString)")
        try DataLayout.prepare(root)
        let store = AccountStore(paths: CCHPaths(root: root))
        for d in [store.paths.baseDir, store.paths.accountsDir, store.paths.runDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let config = AccountConfig(id: AccountID("runtime-probe")!, displayName: "Probe",
                                   macAddress: "02:00:00:00:00:01", cpus: 2, memoryMiB: 2048,
                                   network: .fixedNode, proxy: nil, createdAt: Date(), machineIdB64: "AAAA")
        let gate = NetGate()
        let runtime = AccountRuntime(config: config, store: store, netGate: gate)
        let instance = runtime.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        runtime.gatewayDidArm(4, generation: gate.current)
        runtime.gatewayStateChanged(.connected, epoch: 4, instance: instance)
        return (runtime, gate, store)
    }

    /// Measured on Apple Silicon (2026-12): with the main actor blocked for 2 s the NetGate revocation
    /// lands ≈2000 ms after the path change (CI ≈2.2 s), past the ≤1 s floor. This records today's
    /// behaviour as evidence for the Phase 2 narrow fix (revoke off the main actor); that fix must flip
    /// this bound and should drive the production event entry instead of this hand-made post.
    func testHostRevocationWaitsForBlockedMainActor() throws {
        let (runtime, gate, store) = try fixture()
        defer { runtime.teardown(error: nil); try? FileManager.default.removeItem(at: store.paths.root) }
        XCTAssertTrue(runtime.netConnected)
        let watcher = HostNetworkWatcher(pathActions: .init(
            invalidate: { runtime.hostNetworkInvalidated($0) }, recover: { _ in }))
        defer { watcher.stop() }
        watcher.observe(.init(satisfied: true, interfaces: ["en0"]))
        let armed = gate.current

        // Handshake: the observer starts polling only once the event is timestamped and enqueued, and
        // both happen on the main thread immediately before it blocks, so scheduling jitter cannot
        // shift the start point. The observer gives up after an explicit deadline.
        let enqueued = DispatchSemaphore(value: 0)
        let observed = expectation(description: "observer finished")
        let lock = NSLock()
        var changed: ContinuousClock.Instant?
        var latency: Duration?
        DispatchQueue.global().async {
            enqueued.wait()
            guard let start = lock.withLock({ changed }) else { return observed.fulfill() }
            let deadline = start + .seconds(5)
            while gate.current == armed && ContinuousClock.now < deadline { usleep(1_000) }
            if gate.current != armed { lock.withLock { latency = .now - start } }
            observed.fulfill()
        }
        let deliver = { watcher.observe(.init(satisfied: true, interfaces: ["en7"])) }
        lock.withLock { changed = .now }
        DispatchQueue.main.async { MainActor.assumeIsolated { deliver() } } // as pathUpdateHandler does
        enqueued.signal()
        Thread.sleep(forTimeInterval: 2) // the main actor is stuck (e.g. a long synchronous UI or I/O step)
        wait(for: [observed], timeout: 6)

        let measured = try XCTUnwrap(lock.withLock { latency }, "NetGate was not revoked within 5 s")
        print("HostRevocationMainActorProbeTests: path change → NetGate revoke took \(measured) with main blocked 2 s")
        XCTAssertFalse(runtime.netConnected)
        XCTAssertGreaterThan(measured, .seconds(1), "Revocation no longer waits for the main actor: update this probe")
    }
}

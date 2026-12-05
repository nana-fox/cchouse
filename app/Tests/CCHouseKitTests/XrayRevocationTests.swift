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

    private func waitForLog(_ needle: String, timeout: TimeInterval = 3) -> Bool {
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

    /// A restart right after an unexpected exit (manual retry) must not truncate the log before the
    /// previous child's drain has written its exit line.
    func testRelaunchWaitsForPreviousLogToFinish() throws {
        let xray = XraySupervisor(logURL: logURL)
        let fired = expectation(description: "onUnexpectedExit")
        xray.onUnexpectedExit = { _ in fired.fulfill() }
        try xray.launch(child("sleep 2 & exit 9"), config: Data())
        wait(for: [fired], timeout: 3)
        let old = try FileHandle(forReadingFrom: logURL) // the first child's log, even once replaced
        defer { try? old.close() }
        xray.onUnexpectedExit = nil
        try xray.launch(child("exec sleep 30"), config: Data())
        defer { xray.stop() }
        let first = String(decoding: try old.readToEnd() ?? Data(), as: UTF8.self)
        XCTAssertTrue(first.contains("xray: 已退出 (status 9)"), first)
    }
}

/// Probe for #122 item 2: host-network revocation goes NWPathMonitor queue → `DispatchQueue.main.async`
/// → `HostNetworkWatcher.observe` → `AccountRuntime.hostNetworkInvalidated` (revokes the NetGate
/// generation, then queues `gateway.pause()`), so all of it waits for the main actor.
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

    /// Measured on Apple Silicon (2026-12): with the main actor blocked for 2 s the revocation lands
    /// ≈2000 ms after the path change, i.e. past the ≤1 s floor. This records today's behaviour as the
    /// evidence for the Phase 2 narrow fix (revoke off the main actor); that fix must flip this bound.
    func testHostRevocationWaitsForBlockedMainActor() throws {
        let (runtime, gate, store) = try fixture()
        defer { runtime.teardown(error: nil); try? FileManager.default.removeItem(at: store.paths.root) }
        XCTAssertTrue(runtime.netConnected)
        let watcher = HostNetworkWatcher(pathActions: .init(
            invalidate: { runtime.hostNetworkInvalidated($0) }, recover: { _ in }))
        defer { watcher.stop() }
        watcher.observe(.init(satisfied: true, interfaces: ["en0"]))
        let armed = gate.current

        let blocked = DispatchSemaphore(value: 0)
        let revoked = expectation(description: "NetGate revoked")
        let lock = NSLock()
        var latency: Duration?
        let deliver = { watcher.observe(.init(satisfied: true, interfaces: ["en7"])) }
        DispatchQueue.global().async {
            blocked.wait()
            let changed = ContinuousClock.now
            // Exactly what HostNetworkWatcher's pathUpdateHandler does with a path change.
            DispatchQueue.main.async { MainActor.assumeIsolated { deliver() } }
            while gate.current == armed { usleep(1_000) }
            lock.withLock { latency = .now - changed }
            revoked.fulfill()
        }
        blocked.signal()
        Thread.sleep(forTimeInterval: 2) // the main actor is stuck (e.g. a long synchronous UI or I/O step)
        wait(for: [revoked], timeout: 3)

        let measured = try XCTUnwrap(lock.withLock { latency })
        print("HostRevocationMainActorProbeTests: path change → NetGate revoke took \(measured) with main blocked 2 s")
        XCTAssertFalse(runtime.netConnected)
        XCTAssertGreaterThan(measured, .seconds(1), "Revocation no longer waits for the main actor: update this probe")
    }
}

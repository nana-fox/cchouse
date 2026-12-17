import CCHCore
import CCHGateway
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

    func testOldExitWhileReplacementIsQueuedCannotRevokeNewGeneration() throws {
        let xray = XraySupervisor(logURL: logURL)
        defer { xray.stop() }
        let gate = NetGate()
        let exited = DispatchSemaphore(value: 0)
        // Mirror connectNetwork: prepare on the main actor, launch later on the network queue.
        func prepare(_ process: Process, generation: Int) -> () throws -> Void {
            let onExit: (Int32) -> Void = { _ in
                _ = gate.advance(ifCurrent: generation)
                exited.signal()
            }
            return { try xray.launch(process, config: Data(), onUnexpectedExit: onExit) }
        }
        let old = child("exec sleep 30")
        try prepare(old, generation: gate.open())()
        let current = gate.advance()
        let launchReplacement = prepare(child("exit 9"), generation: current)
        old.terminate()
        XCTAssertEqual(exited.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(gate.forwardingIsCurrent(current), "old exit revoked the queued replacement")
        try launchReplacement()
        XCTAssertEqual(exited.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(gate.current, current + 1)
        XCTAssertTrue(waitForLog("xray: 已退出 (status 9)"))
    }

    /// The backgrounded `sleep` inherits the output pipe's write end, so the drain cannot see EOF and
    /// waits out its full 1 s. Revocation must not sit behind it (before the fix: ~1000 ms).
    func testUnexpectedExitRevokesBeforeDiagnosticsDrain() throws {
        let xray = XraySupervisor(logURL: logURL)
        let fired = expectation(description: "onUnexpectedExit")
        let lock = NSLock()
        var status: Int32?
        var firedAt: ContinuousClock.Instant?
        let onExit: (Int32) -> Void = { code in
            lock.withLock { status = code; firedAt = .now }
            fired.fulfill()
        }
        let launched = ContinuousClock.now
        try xray.launch(child("echo 'failed to dial upstream'; sleep 2 & exit 7"), config: Data(), onUnexpectedExit: onExit)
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
        let onExit: (Int32) -> Void = { code in
            lock.withLock { status = code }
            reported.signal()
        }
        var duringLaunch: DispatchTimeoutResult?
        xray.launchHook = { if $0 == .afterRun { duringLaunch = reported.wait(timeout: .now() + 3) } }
        try xray.launch(child("exit 7"), config: Data(), onUnexpectedExit: onExit)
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
        let onExit: (Int32) -> Void = { _ in fired.fulfill() }
        xray.launchHook = { [unowned xray] in if $0 == .afterRun { xray.stop() } }
        try xray.launch(child("exec sleep 30"), config: Data(), onUnexpectedExit: onExit)
        XCTAssertFalse(xray.isRunning)
        wait(for: [fired], timeout: 1.5)
        XCTAssertTrue(waitForLog("xray: 已退出 (status \(SIGTERM))"), log())
    }

    /// `stop()` takes the child before `run()`, so it has nothing to terminate yet. The late start must
    /// still end in a bounded stop, even for a child that ignores SIGTERM (SIGKILL fallback).
    func testStopBeforeRunLeavesNoLiveChild() throws {
        let xray = XraySupervisor(logURL: logURL)
        let fired = expectation(description: "no onUnexpectedExit after stop()")
        fired.isInverted = true
        let onExit: (Int32) -> Void = { _ in fired.fulfill() }
        // The child confirms it ignores SIGTERM before launch reaches its own clean-up.
        let ready = dir.appendingPathComponent("ready").path
        xray.launchHook = { [unowned xray] point in
            switch point {
            case .beforeLogReplace: break
            case .beforeRun: xray.stop()
            case .afterRun:
                let deadline = Date().addingTimeInterval(3)
                while !FileManager.default.fileExists(atPath: ready) && Date() < deadline { usleep(5_000) }
            }
        }
        let p = child("trap '' TERM; : > '\(ready)'; exec sleep 30")
        try xray.launch(p, config: Data(), onUnexpectedExit: onExit)
        XCTAssertFalse(xray.isRunning)
        let pid = p.processIdentifier
        XCTAssertGreaterThan(pid, 0)
        let deadline = Date().addingTimeInterval(2)
        while kill(pid, 0) == 0 && Date() < deadline { usleep(10_000) }
        XCTAssertNotEqual(kill(pid, 0), 0, "a child started after stop() is still alive")
        XCTAssertFalse(XraySupervisor.liveChildren.contains(pid))
        wait(for: [fired], timeout: 0.5)
    }

    /// `stop()` takes the child first (`mine` guard): no revocation callback, yet the log is finished.
    func testStopSuppressesCallbackAndStillFinishesLog() throws {
        let xray = XraySupervisor(logURL: logURL)
        let fired = expectation(description: "no onUnexpectedExit after stop()")
        fired.isInverted = true
        let onExit: (Int32) -> Void = { _ in fired.fulfill() }
        try xray.launch(child("echo 'failed to dial upstream'; sleep 2 & exec sleep 30"), config: Data(), onUnexpectedExit: onExit)
        XCTAssertTrue(waitForLog("xray: 连接上游失败"), log())
        xray.stop()
        XCTAssertFalse(xray.isRunning)
        wait(for: [fired], timeout: 1.5)
        XCTAssertTrue(waitForLog("xray: 已退出 (status \(SIGTERM))"), log())
    }

    /// A restart right after an unexpected exit (manual retry) replaces the log only after the previous
    /// child's drain wrote its exit line. The lingering `sleep` holds gen-1's drain open for its full
    /// second; the hook reads the file synchronously right before it is replaced.
    func testRelaunchReplacesLogOnlyAfterPreviousExitLine() throws {
        let xray = XraySupervisor(logURL: logURL)
        let fired = expectation(description: "onUnexpectedExit")
        let onExit: (Int32) -> Void = { _ in fired.fulfill() }
        try xray.launch(child("echo 'failed to dial upstream'; sleep 2 & exit 9"), config: Data(), onUnexpectedExit: onExit)
        wait(for: [fired], timeout: 3)
        let before = try XCTUnwrap(inode())
        var atReplace: String?
        xray.launchHook = { [logURL] point in
            if point == .beforeLogReplace { atReplace = try? String(contentsOf: logURL, encoding: .utf8) }
        }
        try xray.launch(child("exec sleep 30"), config: Data())
        defer { xray.stop() }
        let old = try XCTUnwrap(atReplace, "the log was replaced without the hook")
        XCTAssertTrue(old.contains("xray: 连接上游失败"), old)
        XCTAssertTrue(old.contains("xray: 已退出 (status 9)"), "replaced before the exit line: \(old)")
        XCTAssertNotEqual(inode(), before, "a finished previous log is replaced")
    }

    /// The previous termination handler is still busy past the 1.5 s wait (here: a slow callback). The
    /// relaunch must not replace the file; the late exit line and the new child's lines share it.
    func testRelaunchAfterWaitTimeoutKeepsPreviousLog() throws {
        let xray = XraySupervisor(logURL: logURL)
        let fired = expectation(description: "onUnexpectedExit")
        let onExit: (Int32) -> Void = { _ in
            fired.fulfill()
            Thread.sleep(forTimeInterval: 2.5)
        }
        try xray.launch(child("exit 9"), config: Data(), onUnexpectedExit: onExit)
        wait(for: [fired], timeout: 3)
        let before = try XCTUnwrap(inode())
        let started = ContinuousClock.now
        try xray.launch(child("echo 'failed to dial upstream'; exec sleep 30"), config: Data())
        defer { xray.stop() }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(1400), "launch did not wait")
        XCTAssertEqual(inode(), before, "log replaced while the previous exit line was pending")
        XCTAssertTrue(waitForLog("xray: 已退出 (status 9)"), log())
        XCTAssertTrue(waitForLog("xray: 连接上游失败"), log())
        XCTAssertEqual(inode(), before)
    }

    /// On that timeout path each child keeps its own line parser: gen-1's unterminated `[error] reality`
    /// must not swallow gen-2's `failed to dial upstream` line.
    func testRelaunchAfterWaitTimeoutKeepsParsersApart() throws {
        let xray = XraySupervisor(logURL: logURL)
        let fired = expectation(description: "onUnexpectedExit")
        let onExit: (Int32) -> Void = { _ in
            fired.fulfill()
            Thread.sleep(forTimeInterval: 2.5)
        }
        try xray.launch(child("printf '[error] reality'; exit 9"), config: Data(), onUnexpectedExit: onExit)
        wait(for: [fired], timeout: 3)
        let before = try XCTUnwrap(inode())
        try xray.launch(child("echo 'failed to dial upstream'; exec sleep 30"), config: Data())
        defer { xray.stop() }
        XCTAssertTrue(waitForLog("xray: 连接上游失败"), log())
        XCTAssertTrue(waitForLog("xray: 已退出 (status 9)"), log())
        XCTAssertTrue(log().contains("xray: TLS/REALITY 握手失败"), log()) // gen-1's tail, classified at its exit
        XCTAssertEqual(xray.diagnostics, ["连接上游失败"], "gen-2's labels are its own")
        XCTAssertEqual(inode(), before)
    }

    /// Generations appending to one file share its 64 KiB cap, yet keep their own parser state.
    func testForkedLogsShareTheByteCapButNotParserState() throws {
        let cap = 64 * 1024
        let gen1 = try XrayDiagnosticLog(url: logURL)
        gen1.feed(Data("[error] reality".utf8)) // unterminated tail
        let gen2 = gen1.forkAppending()
        for i in 0..<2_000 {
            for log in [gen1, gen2] {
                log.feed(Data("[Error] failed to dial \(i): timeout\n[Warning] w\n".utf8))
            }
        }
        gen2.finish(status: 0)
        gen1.finish(status: 9)
        var st = stat()
        XCTAssertEqual(lstat(logURL.path, &st), 0)
        XCTAssertLessThanOrEqual(Int(st.st_size), cap)
        XCTAssertGreaterThan(Int(st.st_size), cap - 128, "the cap was reached")
        XCTAssertTrue(log().hasSuffix("\n"), "only whole lines are written")
        XCTAssertEqual(gen2.failures, ["连接上游失败"], "gen-1's tail leaked into gen-2")
        XCTAssertEqual(gen1.failures, ["TLS/REALITY 握手失败", "连接上游失败"])
    }
}

/// #135 (from the #122 item 2 probe). A host path change goes NWPathMonitor queue →
/// `HostNetworkWatcher.handlePathUpdate` → watcher queue → `HostRevocationHandle.hostPathChanged`,
/// which advances the NetGate generation and queues `gateway.pause()` without waiting for the main
/// actor. Before the fix the revocation waited behind a blocked main thread (measured 2.006–2.011 s
/// with the main actor blocked 2 s); every probe here blocks it 2 s and requires < 500 ms.
@MainActor
final class HostRevocationMainActorProbeTests: XCTestCase {
    typealias Signature = NetworkChangeFilter.Signature
    private let wifi = Signature(satisfied: true, interfaces: ["en0"])
    private let wired = Signature(satisfied: true, interfaces: ["en7"])
    private let offline = Signature(satisfied: false, interfaces: [])

    private func fixture() throws -> (AccountRuntime, NetGate, AccountStore, UUID) {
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
        connect(runtime, gate, epoch: 4, instance: instance)
        return (runtime, gate, store, instance)
    }

    private func connect(_ runtime: AccountRuntime, _ gate: NetGate, epoch: UInt64, instance: UUID) {
        runtime.gatewayDidArm(epoch, generation: gate.current)
        runtime.gatewayStateChanged(.connected, epoch: epoch, instance: instance)
    }

    func testFailedGatewayFlushDoesNotScheduleReconnect() throws {
        let (runtime, gate, store, instance) = try fixture()
        defer { runtime.teardown(error: nil); try? FileManager.default.removeItem(at: store.paths.root) }
        let gateway = try Gateway { _ in }
        runtime.attachGatewayForTesting(gateway)
        try store.secrets.save(.init(exit: "socks5://192.0.2.1:1080"), for: runtime.id)

        backpressureGateway(gateway)
        XCTAssertEqual(pauseUntilFailure(gateway), .flushFailed)

        runtime.gatewayStateChanged(.pausedDisconnected, epoch: 4, instance: instance)
        XCTAssertEqual(runtime.phase, .pausedDisconnected)
        XCTAssertFalse(runtime.reconnecting)
        XCTAssertEqual(runtime.retryCount, 0)
        XCTAssertFalse(gate.acceptsTraffic)
        XCTAssertEqual(runtime.networkError, AccountRuntime.gatewayFlushFailure)
        XCTAssertNil(runtime.networkRetrySecret(userInitiated: false))
        runtime.reconnectNow()
        XCTAssertEqual(runtime.retryCount, 0)
        XCTAssertEqual(runtime.phase, .pausedDisconnected)
        XCTAssertEqual(runtime.mode, .fixedNode)
        XCTAssertEqual(runtime.networkError, AccountRuntime.gatewayFlushFailure)
    }

    func testTerminalGatewayCallbackSurvivesHostOutageAndIsScopedToVM() throws {
        let (runtime, gate, store, instance) = try fixture()
        defer { runtime.teardown(error: nil); try? FileManager.default.removeItem(at: store.paths.root) }
        let gateway = try runtime.makeGateway(for: instance)
        runtime.attachGatewayForTesting(gateway)
        let original = ProxySecret(exit: "socks5://192.0.2.1:1080")
        var stored = runtime.config
        stored.proxy = AccountStore.proxyBlock(id: runtime.id, node: try NodeURI.parse(original.exit).get(), secret: original)
        try store.save(stored)
        try store.secrets.save(original, for: runtime.id)
        backpressureGateway(gateway)
        runtime.hostNetworkInvalidated(offline)
        XCTAssertEqual(pauseUntilFailure(gateway), .flushFailed)

        let settled = expectation(description: "terminal callback passed through the gateway queue and main actor")
        runtime.hostRevocation.gatewayQueue.async { DispatchQueue.main.async { settled.fulfill() } }
        wait(for: [settled], timeout: 1)
        XCTAssertEqual(runtime.networkError, AccountRuntime.gatewayFlushFailure)
        XCTAssertFalse(gate.acceptsTraffic)
        XCTAssertTrue(runtime.pluginNetworkPaused)

        let failedGeneration = gate.current
        runtime.hostNetworkRestored(wifi)
        runtime.hostNetworkRecovered()
        runtime.reconnectNow()
        XCTAssertEqual(gate.current, failedGeneration)
        XCTAssertFalse(runtime.reconnecting)
        XCTAssertEqual(runtime.retryCount, 0)

        let replacementSecret = ProxySecret(exit: "socks5://192.0.2.2:1080")
        try runtime.applyNewNode(secret: replacementSecret, node: try NodeURI.parse(replacementSecret.exit).get(), probe: nil)
        XCTAssertEqual(try store.secrets.load(runtime.id), replacementSecret)
        XCTAssertFalse(gate.acceptsTraffic)
        XCTAssertEqual(runtime.networkError, AccountRuntime.gatewayFlushFailure)

        runtime.teardown(error: nil)
        let replacement = runtime.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        runtime.didStartMachine(for: replacement, scheduleDeadline: { _ in }, connectGuest: {})
        runtime.recordGatewayFlushFailure(for: instance)
        connect(runtime, gate, epoch: 4, instance: replacement)
        XCTAssertEqual(runtime.phase, .online)
        XCTAssertTrue(gate.acceptsTraffic)
        XCTAssertNil(runtime.networkError)
    }

    private func backpressureGateway(_ gateway: Gateway) {
        // The real Rust writer cannot deliver its flush barrier while the guest stops reading.
        let fd = gateway.guestFD
        var receiveBuffer: Int32 = 1024
        XCTAssertEqual(setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer,
                                  socklen_t(MemoryLayout<Int32>.size)), 0)
        let arp: [UInt8] = [
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 2, 0, 0, 0, 0, 2, 0x08, 0x06,
            0, 1, 0x08, 0, 6, 4, 0, 1, 2, 0, 0, 0, 0, 2, 10, 98, 0, 2,
            0, 0, 0, 0, 0, 0, 10, 98, 0, 1
        ]
        for _ in 0..<128 {
            XCTAssertEqual(arp.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }, arp.count)
        }
    }

    private func pauseUntilFailure(_ gateway: Gateway) -> Gateway.Failure? {
        let deadline = ContinuousClock.now + .seconds(1)
        var failure: Gateway.Failure?
        repeat { failure = gateway.pause() } while failure == nil && ContinuousClock.now < deadline
        return failure
    }

    /// The production wiring (AppModel): revoke on the watcher queue, reconcile on the main actor.
    private func watcher(_ runtime: AccountRuntime, debounce: TimeInterval = 2,
                         recover: @escaping @MainActor () -> Void = {}) -> HostNetworkWatcher {
        HostNetworkWatcher(debounce: debounce, pathChanged: { [handle = runtime.hostRevocation] in
            handle.hostPathChanged($0)
        }, pathActions: .init(invalidate: { runtime.hostNetworkInvalidated($0) },
                              restored: { runtime.hostNetworkRestored($0) },
                              recoverAtEpoch: { _, epoch in
                                  runtime.hostNetworkRecovered(hostEpoch: epoch)
                                  recover()
                              }))
    }

    /// Runs `deliver` (the path updates) while the main thread is blocked for 2 s and returns how long
    /// `revoked` took to become true, polled off the main thread.
    private func latencyWithMainBlocked(deliver: @escaping @Sendable () -> Void,
                                        revoked: @escaping @Sendable () -> Bool) throws -> Duration {
        // Handshake: the observer starts polling only once the event is timestamped and delivered on
        // the main thread immediately before it blocks, so scheduling jitter cannot shift the start
        // point. The observer gives up after an explicit deadline.
        let delivered = DispatchSemaphore(value: 0)
        let observed = expectation(description: "observer finished")
        let lock = NSLock()
        var changed: ContinuousClock.Instant?
        var latency: Duration?
        DispatchQueue.global().async {
            delivered.wait()
            guard let start = lock.withLock({ changed }) else { return observed.fulfill() }
            let deadline = start + .seconds(5)
            while !revoked() && ContinuousClock.now < deadline { usleep(1_000) }
            if revoked() { lock.withLock { latency = .now - start } }
            observed.fulfill()
        }
        lock.withLock { changed = .now }
        deliver()
        delivered.signal()
        Thread.sleep(forTimeInterval: 2) // the main actor is stuck (e.g. a long synchronous UI or I/O step)
        wait(for: [observed], timeout: 6)
        return try XCTUnwrap(lock.withLock { latency }, "not revoked within 5 s")
    }

    func testHostRevocationWaitsForBlockedMainActor() throws {
        let (runtime, gate, store, _) = try fixture()
        defer { runtime.teardown(error: nil); try? FileManager.default.removeItem(at: store.paths.root) }
        XCTAssertTrue(runtime.netConnected)
        let watcher = watcher(runtime)
        defer { watcher.stop() }
        watcher.observe(wifi)
        let armed = gate.current

        let wired = wired
        let measured = try latencyWithMainBlocked(deliver: { watcher.handlePathUpdate(wired) },
                                                  revoked: { gate.current != armed })
        print("HostRevocationMainActorProbeTests: path change → NetGate revoke took \(measured) with main blocked 2 s")
        XCTAssertLessThan(measured, .milliseconds(500), "Host revocation waited for the blocked main actor")
        XCTAssertEqual(gate.current, armed + 1)
        XCTAssertThrowsError(try gate.admit(armed))
        let settled = expectation(description: "main actor reconciled")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 1)
        XCTAssertFalse(runtime.netConnected)
        XCTAssertEqual(gate.current, armed + 1, "the main actor must not revoke a second time")
    }

    /// Real libcch_gateway.a: the gateway is armed at a SOCKS5 listener that accepts but never answers,
    /// so its admission probe holds upstream connections open. The host revocation's `pause()` must
    /// cancel them (the listener sees them closed) within 500 ms although the main actor is blocked.
    func testRealGatewayPausesOffMainActor() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &addr) { ptr in
            try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(Darwin.bind(listener, $0, len), 0)
                XCTAssertEqual(getsockname(listener, $0, &len), 0)
                guard listen(listener, 8) == 0 else { throw POSIXError(.EADDRINUSE) }
            }
        }
        let port = UInt16(bigEndian: addr.sin_port)

        let gate = NetGate()
        gate.open()
        let handle = HostRevocationHandle(netGate: gate)
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "probe.gateway.callbacks")) { _, _ in }
        defer { handle.gatewayQueue.sync { gw.stop() } }
        handle.publish(armed: true, gateway: gw)
        try handle.gatewayQueue.sync { _ = try gw.setProxy(ipv4: "127.0.0.1", port: port, user: nil, pass: nil) }
        let upstream = accept(listener, nil, nil)
        XCTAssertGreaterThanOrEqual(upstream, 0, "the admission probe never reached the upstream")
        defer { close(upstream) }
        var timeout = timeval(tv_sec: 0, tv_usec: 1_000)
        setsockopt(upstream, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        // Drain the SOCKS5 greeting; the probe now waits for a reply that never comes.
        var buf = [UInt8](repeating: 0, count: 64)
        let closed = NSLock()
        let upstreamClosed: @Sendable () -> Bool = {
            // Only the observer polls after the greeting; the lock keeps reads ordered with it.
            closed.withLock {
                var byte = [UInt8](repeating: 0, count: 64)
                let n = recv(upstream, &byte, byte.count, 0)
                return n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK)
            }
        }
        _ = recv(upstream, &buf, buf.count, 0)
        // Control: without a host change the probe keeps its upstream connection open.
        let control = ContinuousClock.now + .milliseconds(300)
        while ContinuousClock.now < control {
            XCTAssertFalse(upstreamClosed(), "the probe connection closed before the host change")
            usleep(10_000)
        }

        let watcher = HostNetworkWatcher(pathChanged: { handle.hostPathChanged($0) },
                                         pathActions: .init(invalidate: { _ in }, recover: { _ in }))
        defer { watcher.stop() }
        watcher.observe(wifi)
        let wired = wired
        let measured = try latencyWithMainBlocked(deliver: { watcher.handlePathUpdate(wired) },
                                                  revoked: upstreamClosed)
        print("HostRevocationMainActorProbeTests: path change → real gateway pause closed the upstream in \(measured) with main blocked 2 s")
        XCTAssertLessThan(measured, .milliseconds(500), "the real gateway pause waited for the blocked main actor")
        XCTAssertNotEqual(gate.current, 1)
    }

    /// `en0 → en7 → lost`: one revocation only, and the en7 recovery that fired on the watcher queue
    /// while the main actor was blocked is superseded by the loss.
    func testSwitchThenLossRevokesOnceAndCancelsRecovery() throws {
        let (runtime, gate, store, _) = try fixture()
        defer { runtime.teardown(error: nil); try? FileManager.default.removeItem(at: store.paths.root) }
        let recovery = expectation(description: "the switched path must not recover after the loss")
        recovery.isInverted = true
        let watcher = watcher(runtime, debounce: 0.05) { recovery.fulfill() }
        defer { watcher.stop() }
        watcher.observe(wifi)
        let armed = gate.current

        let (wired, offline) = (wired, offline)
        let measured = try latencyWithMainBlocked(deliver: {
            DispatchQueue.global().async {
                watcher.handlePathUpdate(wired)
                usleep(200_000) // past the debounce: the en7 recovery is already queued for the main actor
                watcher.handlePathUpdate(offline)
            }
        }, revoked: { gate.current != armed })
        print("HostRevocationMainActorProbeTests: switch then loss revoked in \(measured) with main blocked 2 s")
        XCTAssertLessThan(measured, .milliseconds(500))
        wait(for: [recovery], timeout: 0.3)
        XCTAssertEqual(gate.current, armed + 1, "the loss must not advance the gate a second time")
        XCTAssertFalse(runtime.netConnected)
        runtime.reconnectNow()
        XCTAssertTrue(runtime.networkError?.contains("这台 Mac 尚未联网") == true, "the loss must still be pending")
    }

    /// A manual retry during the debounce ends the outage; the next host change must revoke again
    /// immediately.
    func testManualRetryRearmsHostRevocation() throws {
        let (runtime, gate, store, instance) = try fixture()
        defer { runtime.teardown(error: nil); try? FileManager.default.removeItem(at: store.paths.root) }
        try store.secrets.save(.init(exit: "socks5://192.0.2.1:1080"), for: runtime.id)
        let watcher = watcher(runtime, debounce: 10)
        defer { watcher.stop() }
        watcher.observe(wifi)
        let first = gate.current
        let wired = wired
        let firstLatency = try latencyWithMainBlocked(deliver: { watcher.handlePathUpdate(wired) },
                                                      revoked: { gate.current != first })
        XCTAssertLessThan(firstLatency, .milliseconds(500))
        let settled = expectation(description: "main actor reconciled")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 1)
        XCTAssertFalse(runtime.netConnected)

        XCTAssertNotNil(runtime.pendingHostPath)
        runtime.reconnectNow()
        XCTAssertNil(runtime.pendingHostPath, "the manual retry ended the host outage")
        XCTAssertEqual(runtime.retryCount, 0, "zero-failure host-switch retry must not fabricate retryCount")
        connect(runtime, gate, epoch: 8, instance: instance)
        XCTAssertTrue(runtime.netConnected)
        let rearmed = gate.current

        let wifi = wifi
        let measured = try latencyWithMainBlocked(deliver: { watcher.handlePathUpdate(wifi) },
                                                  revoked: { gate.current != rearmed })
        print("HostRevocationMainActorProbeTests: change after a manual retry revoked in \(measured) with main blocked 2 s")
        XCTAssertLessThan(measured, .milliseconds(500), "the outage latch survived the manual retry")
    }

    /// P1 (Codex round 1): the recovery passed the watcher's main-actor check, then the loss was
    /// classified before the runtime acted on it. The stale recovery must neither end the outage nor
    /// take a new connection generation.
    func testStaleRecoveryAfterLossIsRejected() throws {
        let (runtime, gate, store, _) = try fixture()
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "probe.stale.callbacks")) { _, _ in }
        defer { runtime.teardown(error: nil); try? FileManager.default.removeItem(at: store.paths.root) }
        runtime.attachGatewayForTesting(gw)
        try store.secrets.save(.init(exit: "socks5://192.0.2.1:1080"), for: runtime.id)
        let offline = offline
        let recovered = expectation(description: "recovery reached the runtime")
        var box: HostNetworkWatcher?
        let handle = runtime.hostRevocation
        let watcher = HostNetworkWatcher(debounce: 0.05, pathChanged: { handle.hostPathChanged($0) },
                                         pathActions: .init(invalidate: { runtime.hostNetworkInvalidated($0) },
                                                            recoverAtEpoch: { _, epoch in
            // The loss lands on the watcher queue between the watcher's check and the runtime.
            box?.handlePathUpdate(offline)
            waitForHostEpoch(handle, after: epoch)
            runtime.hostNetworkRecovered(hostEpoch: epoch)
            recovered.fulfill()
        }))
        box = watcher
        defer { watcher.stop() }
        watcher.observe(wifi)
        watcher.observe(wired)
        let revoked = gate.current
        wait(for: [recovered], timeout: 2)
        XCTAssertEqual(gate.current, revoked, "the stale recovery took a new connection generation")
        XCTAssertNil(runtime.networkRetrySecret(userInitiated: false), "the stale recovery ended the outage")
    }

    /// P1 (Codex round 1): a connection is authorized, and its gateway command admitted, only on the
    /// host path it was decided on; a switch or loss in between rejects it even when the outage latch
    /// keeps the gate from advancing a second time.
    func testConnectionIsBoundToHostPathEpoch() throws {
        let gate = NetGate()
        gate.open()
        let handle = HostRevocationHandle(netGate: gate)
        handle.publish(armed: true, gateway: nil)
        let start = handle.currentHostEpoch
        let (gen, epoch) = try granted(handle.beginConnect(expectedHostEpoch: nil))
        XCTAssertNoThrow(try handle.admit(gen, hostEpoch: epoch))

        // Switch after the generation was taken: the gateway command is refused.
        XCTAssertTrue(handle.hostPathChanged(.init(epoch: start + 1, usable: true, revokes: true)))
        XCTAssertThrowsError(try handle.admit(gen, hostEpoch: epoch))
        let revoked = gate.current
        // A decision taken on the old path cannot start a connection.
        guard case .superseded = handle.beginConnect(expectedHostEpoch: epoch) else { return XCTFail("stale epoch connected") }
        XCTAssertEqual(gate.current, revoked)

        // Switch → loss: one revocation only, and nothing connects while offline.
        XCTAssertFalse(handle.hostPathChanged(.init(epoch: start + 2, usable: false, revokes: true)))
        XCTAssertEqual(gate.current, revoked)
        XCTAssertFalse(handle.endOutage(expectedHostEpoch: nil))
        guard case .hostPathUnusable = handle.beginConnect(expectedHostEpoch: nil) else { return XCTFail("connected offline") }
        XCTAssertEqual(gate.current, revoked)

        // Restored: only the current epoch may connect, and a generation taken then is admitted until
        // the next event, even one that does not revoke.
        XCTAssertFalse(handle.hostPathChanged(.init(epoch: start + 3, usable: true, revokes: false)))
        guard case .superseded = handle.beginConnect(expectedHostEpoch: start + 1) else { return XCTFail("stale epoch connected") }
        let (next, nextEpoch) = try granted(handle.beginConnect(expectedHostEpoch: start + 3))
        XCTAssertNoThrow(try handle.admit(next, hostEpoch: nextEpoch))
        XCTAssertTrue(handle.hostPathChanged(.init(epoch: start + 4, usable: false, revokes: true)),
                      "a bound connection re-arms the latch, so the next loss revokes again")
        XCTAssertThrowsError(try handle.admit(next, hostEpoch: nextEpoch))
    }

    /// P2 (Codex round 2): a fixed-node account that boots while the Mac is offline cannot dial, and
    /// must still connect automatically once the host path is restored and debounced.
    func testAccountBootedOfflineRecoversWithHostPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-xray-probe-\(UUID().uuidString)")
        try DataLayout.prepare(root)
        let store = AccountStore(paths: CCHPaths(root: root))
        for d in [store.paths.baseDir, store.paths.accountsDir, store.paths.runDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let config = AccountConfig(id: AccountID("runtime-offline-boot")!, displayName: "Probe",
                                   macAddress: "02:00:00:00:00:01", cpus: 2, memoryMiB: 2048,
                                   network: .fixedNode, proxy: nil, createdAt: Date(), machineIdB64: "AAAA")
        let gate = NetGate()
        let runtime = AccountRuntime(config: config, store: store, netGate: gate)
        defer { runtime.teardown(error: nil); try? FileManager.default.removeItem(at: root) }
        try store.secrets.save(.init(exit: "socks5://192.0.2.1:1080"), for: runtime.id)
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "probe.offline-boot.callbacks")) { _, _ in }
        runtime.attachGatewayForTesting(gw)

        // The production wiring (AppModel): the registry receives every host path event.
        let registry = HostRevocationRegistry()
        registry.replace([runtime.hostRevocation])
        let recovered = expectation(description: "the restored path was recovered")
        let watcher = HostNetworkWatcher(debounce: 0.05, pathChanged: { registry.hostPathChanged($0) },
                                         pathActions: .init(invalidate: { runtime.hostNetworkInvalidated($0) },
                                                            restored: { runtime.hostNetworkRestored($0) },
                                                            recoverAtEpoch: { _, epoch in
            runtime.hostNetworkRecovered(hostEpoch: epoch)
            recovered.fulfill()
        }))
        defer { watcher.stop() }
        watcher.observe(wifi)
        watcher.observe(offline)

        // Boot while offline: the first dial (as `start()` makes it) is refused.
        _ = runtime.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        let booted = gate.current
        runtime.reconnectNow(userInitiated: false)
        XCTAssertEqual(gate.current, booted, "dialled while the Mac was offline")

        watcher.observe(wired)
        wait(for: [recovered], timeout: 2)
        XCTAssertGreaterThan(gate.current, booted, "the restored host path did not start a connection")
    }

    /// P2 (Codex round 1): a reconciliation already posted to the main queue must not run after `stop()`.
    func testStopFencesPostedReconciliation() throws {
        let (runtime, _, store, _) = try fixture()
        defer { runtime.teardown(error: nil); try? FileManager.default.removeItem(at: store.paths.root) }
        try store.secrets.save(.init(exit: "socks5://192.0.2.1:1080"), for: runtime.id)
        var invalidated = 0
        let handle = runtime.hostRevocation
        let watcher = HostNetworkWatcher(pathChanged: { handle.hostPathChanged($0) }, pathActions: .init(invalidate: {
            invalidated += 1
            runtime.hostNetworkInvalidated($0)
        }, recover: { _ in }))
        watcher.observe(wifi)
        let baseline = handle.currentHostEpoch
        watcher.handlePathUpdate(wired)
        // Classified on the watcher queue; its reconciliation now waits behind this test on the main queue.
        waitForHostEpoch(handle, after: baseline)
        watcher.stop()
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
        XCTAssertEqual(invalidated, 0, "a reconciliation ran after stop()")
        XCTAssertNotNil(runtime.networkRetrySecret(userInitiated: false), "pendingHostPath was rewritten after stop()")
    }

    /// Path updates queued after `stop()` neither revoke nor recover, and neither does a recovery
    /// scheduled before it.
    func testStopFencesQueuedPathUpdates() throws {
        let (runtime, gate, store, _) = try fixture()
        defer { runtime.teardown(error: nil); try? FileManager.default.removeItem(at: store.paths.root) }
        let recovery = expectation(description: "a stopped watcher does not recover")
        recovery.isInverted = true
        let watcher = watcher(runtime, debounce: 0.05) { recovery.fulfill() }
        watcher.observe(wifi)
        watcher.observe(offline)
        let revoked = gate.current
        watcher.observe(wired) // .restored: a recovery is now pending on the watcher queue
        watcher.stop()
        watcher.handlePathUpdate(wifi)
        watcher.handlePathUpdate(offline)
        wait(for: [recovery], timeout: 0.3)
        XCTAssertEqual(gate.current, revoked)
        XCTAssertFalse(runtime.netConnected)
    }
}

/// Blocks the calling thread (the main actor in these tests) until the watcher queue has delivered a
/// host path event newer than `epoch`.
private func waitForHostEpoch(_ handle: HostRevocationHandle, after epoch: UInt64) {
    let deadline = ContinuousClock.now + .seconds(2)
    while handle.currentHostEpoch <= epoch && ContinuousClock.now < deadline { usleep(1_000) }
}

private struct NotGranted: Error { let authorization: HostRevocationHandle.ConnectAuthorization }

private func granted(_ authorization: HostRevocationHandle.ConnectAuthorization) throws -> (Int, UInt64) {
    guard case .granted(let generation, let hostEpoch) = authorization else { throw NotGranted(authorization: authorization) }
    return (generation, hostEpoch)
}

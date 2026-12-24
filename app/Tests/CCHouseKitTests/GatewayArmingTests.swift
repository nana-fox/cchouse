import CCHCore
import CCHGateway
import Darwin
import XCTest
@testable import CCHouseKit

/// Regression: the Rust gateway reports PAUSED_DISCONNECTED when the *first* probe after SetProxy
/// fails. The old `!reconnecting` guard dropped it and the UI hung on 「正在重试（第 1 次）」.
final class GatewayArmingTests: XCTestCase {
    func testFirstProbeFailureAfterArmingIsReported() {
        var a = GatewayArming()
        XCTAssertEqual(a.armed(7), .ignore)
        XCTAssertEqual(a.callback(.pausedDisconnected, epoch: 7), .failed)
        // Reported once; the retry arms a new epoch.
        XCTAssertEqual(a.callback(.pausedDisconnected, epoch: 7), .ignore)
        XCTAssertNil(a.armedEpoch)
    }

    func testFailureThatOvertakesTheArmingHopIsNotLost() {
        var a = GatewayArming()
        // Probe failed (fast refusal) before the net queue's main-hop with the epoch landed.
        XCTAssertEqual(a.callback(.pausedDisconnected, epoch: 3), .ignore)
        XCTAssertEqual(a.armed(3), .failed)
        XCTAssertNil(a.armedEpoch)
    }

    func testEarlyConnectedIsHonouredAndLaterLossFails() {
        var a = GatewayArming()
        XCTAssertEqual(a.callback(.connected, epoch: 4), .ignore)
        XCTAssertEqual(a.armed(4), .connected)
        XCTAssertEqual(a.callback(.connected, epoch: 4), .connected)
        // Upstream lost later (probe every 15 s): same epoch → failure → backoff.
        XCTAssertEqual(a.callback(.pausedDisconnected, epoch: 4), .failed)
    }

    func testOwnPausesAndStaleArmingsAreIgnored() {
        var a = GatewayArming()
        _ = a.armed(10)
        // Our pause() / setProxy's pre-pause run under their own throw-away epochs.
        XCTAssertEqual(a.callback(.pausedDisconnected, epoch: 9), .ignore)
        XCTAssertEqual(a.callback(.pausedDisconnected, epoch: 11), .ignore)
        // ...and a remembered early failure for 11 must not leak into arming 12.
        XCTAssertEqual(a.armed(12), .ignore)
        XCTAssertEqual(a.callback(.connected, epoch: 12), .connected)
    }

    func testResetForgetsEverything() {
        var a = GatewayArming()
        _ = a.armed(5)
        a.reset()
        XCTAssertEqual(a.callback(.pausedDisconnected, epoch: 5), .ignore)
        XCTAssertEqual(a, { var b = GatewayArming(); _ = b.callback(.pausedDisconnected, epoch: 5); return b }())
    }

    /// The runtime routes gateway callbacks only through GatewayArming (no `!reconnecting` guard).
    func testRuntimeNoLongerGatesOnReconnecting() throws {
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/AccountRuntime+Network.swift").standardizedFileURL, encoding: .utf8)
        XCTAssertFalse(src.contains("!reconnecting"))
        XCTAssertTrue(src.contains("arming.callback(state, epoch: epoch, pauseReason: pauseReason)"))
        XCTAssertTrue(src.contains("self.arming.armed(epoch)"))
    }

    func testDnsHijackPauseReasonProducesFailedDnsHijackAfterAndBeforeArming() {
        var after = GatewayArming()
        XCTAssertEqual(after.armed(7), .ignore)
        XCTAssertEqual(after.callback(.pausedDisconnected, epoch: 7, pauseReason: .dnsHijack), .failedDnsHijack)
        XCTAssertEqual(after.callback(.pausedDisconnected, epoch: 7, pauseReason: .dnsHijack), .ignore)
        XCTAssertNil(after.armedEpoch)

        var early = GatewayArming()
        XCTAssertEqual(early.callback(.pausedDisconnected, epoch: 3, pauseReason: .dnsHijack), .ignore)
        XCTAssertEqual(early.armed(3), .failedDnsHijack)
        XCTAssertNil(early.armedEpoch)

        var stale = GatewayArming()
        _ = stale.armed(10)
        XCTAssertEqual(stale.callback(.pausedDisconnected, epoch: 11, pauseReason: .dnsHijack), .ignore)
        XCTAssertEqual(stale.armed(12), .ignore)
        XCTAssertEqual(stale.callback(.pausedDisconnected, epoch: 12, pauseReason: .probeFailed), .failed)

        var authAfter = GatewayArming()
        XCTAssertEqual(authAfter.armed(15), .ignore)
        XCTAssertEqual(authAfter.callback(.pausedDisconnected, epoch: 15, pauseReason: .proxyAuth), .failedProxyAuth)
        XCTAssertNil(authAfter.armedEpoch)

        var authEarly = GatewayArming()
        XCTAssertEqual(authEarly.callback(.pausedDisconnected, epoch: 19, pauseReason: .proxyAuth), .ignore)
        XCTAssertEqual(authEarly.armed(19), .failedProxyAuth)
        XCTAssertNil(authEarly.armedEpoch)
    }

    @MainActor
    func testAccountRuntimeHoldsForUserOnGatewayProxyAuthWithoutAutoReconnect() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-gw-auth-\(UUID().uuidString)", isDirectory: true)
        try DataLayout.prepare(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        for d in [store.paths.baseDir, store.paths.accountsDir, store.paths.runDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let config = AccountConfig(id: AccountID("gw-auth")!, displayName: "Auth test",
                                   macAddress: "02:00:00:00:00:01", cpus: 2, memoryMiB: 2048,
                                   network: .fixedNode, proxy: nil, createdAt: Date(), machineIdB64: "AAAA")
        let gate = NetGate()
        let runtime = AccountRuntime(config: config, store: store, netGate: gate)
        defer { runtime.teardown(error: nil) }
        let instance = runtime.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        runtime.initialConnectAttempt = .init(
            vmID: instance,
            requestToken: UUID(),
            generation: gate.current,
            deadline: .now + .seconds(60)
        )
        runtime.pendingConnectProbe = .init(
            generation: gate.current,
            result: ProxyProbe.Result(ip: "1.1.1.1", location: "US", isp: "Test", latencyMs: 10, timezone: nil),
            sampledAt: Date()
        )
        runtime.pendingAcceptedIP = .init(
            vmID: instance,
            nodeBindingGeneration: runtime.nodeReplacementGeneration,
            hostPathEpoch: 0,
            exactIP: "1.1.1.1"
        )

        runtime.gatewayDidArm(6, generation: gate.current)
        runtime.gatewayStateChanged(.pausedDisconnected, epoch: 6, pauseReason: .proxyAuth, instance: instance)

        XCTAssertTrue(runtime.holdForUser, "gateway proxy auth rejection must hold for user instead of retrying")
        XCTAssertFalse(runtime.reconnecting)
        XCTAssertFalse(runtime.netConnected)
        XCTAssertFalse(runtime.isInitialConnectActive, "proxy auth rejection must clear initial-connect state")
        XCTAssertNil(runtime.pendingConnectProbe)
        XCTAssertNil(runtime.pendingAcceptedIP)
        XCTAssertEqual(runtime.retryCount, 0)
        XCTAssertEqual(runtime.networkError, AccountRuntime.gatewayProxyAuthFailure)
        XCTAssertNil(runtime.networkRetrySecret(userInitiated: false))
    }

    @MainActor
    func testAccountRuntimeHoldsForUserOnGatewayDnsHijackWithoutAutoReconnect() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-gw-hijack-\(UUID().uuidString)", isDirectory: true)
        try DataLayout.prepare(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        for d in [store.paths.baseDir, store.paths.accountsDir, store.paths.runDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let config = AccountConfig(id: AccountID("gw-hijack")!, displayName: "Hijack test",
                                   macAddress: "02:00:00:00:00:01", cpus: 2, memoryMiB: 2048,
                                   network: .fixedNode, proxy: nil, createdAt: Date(), machineIdB64: "AAAA")
        let gate = NetGate()
        let runtime = AccountRuntime(config: config, store: store, netGate: gate)
        defer { runtime.teardown(error: nil) }
        let instance = runtime.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        runtime.initialConnectAttempt = .init(
            vmID: instance,
            requestToken: UUID(),
            generation: gate.current,
            deadline: .now + .seconds(60)
        )
        runtime.pendingConnectProbe = .init(
            generation: gate.current,
            result: ProxyProbe.Result(ip: "1.1.1.1", location: "US", isp: "Test", latencyMs: 10, timezone: nil),
            sampledAt: Date()
        )
        runtime.pendingAcceptedIP = .init(
            vmID: instance,
            nodeBindingGeneration: runtime.nodeReplacementGeneration,
            hostPathEpoch: 0,
            exactIP: "1.1.1.1"
        )

        runtime.gatewayDidArm(4, generation: gate.current)
        runtime.gatewayStateChanged(.pausedDisconnected, epoch: 4, pauseReason: .dnsHijack, instance: instance)

        XCTAssertTrue(runtime.holdForUser, "gateway DNS hijack must hold for user instead of retrying")
        XCTAssertFalse(runtime.reconnecting, "gateway DNS hijack must not schedule auto-reconnect")
        XCTAssertFalse(runtime.netConnected)
        XCTAssertFalse(runtime.isInitialConnectActive, "gateway DNS hijack must clear initial-connect state")
        XCTAssertNil(runtime.pendingConnectProbe)
        XCTAssertNil(runtime.pendingAcceptedIP)
        XCTAssertEqual(runtime.retryCount, 0, "gateway DNS hijack must not increment backoff retry count")
        XCTAssertEqual(runtime.networkError, AccountRuntime.gatewayDnsHijackFailure)
        XCTAssertNil(runtime.networkRetrySecret(userInitiated: false), "auto-retry must stay blocked while held")
    }
}

/// Real libcch_gateway.a: a SetProxy whose first probe fails (nothing listens on the port) must
/// call back PAUSED_DISCONNECTED tagged with the epoch SetProxy returned; our own pause must not.
final class GatewayEpochFFITests: XCTestCase {
    func closedLoopbackPort() -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) } }
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return UInt16(bigEndian: a.sin_port) // closed again once fd is closed (never listened)
    }

    func testFirstProbeFailureCarriesTheArmingEpoch() throws {
        let q = DispatchQueue(label: "epoch")
        var events: [(Gateway.State, UInt64)] = []
        let gw = try Gateway(callbackQueue: q) { s, e in events.append((s, e)) }
        defer { gw.stop() }
        XCTAssertNil(gw.pause())
        let port = closedLoopbackPort()
        let epoch = try gw.setProxy(ipv4: "127.0.0.1", port: port, user: nil, pass: nil)
        let deadline = Date().addingTimeInterval(20) // probe timeout is 8 s; refusal is immediate
        var failed = false
        while Date() < deadline, !failed {
            q.sync { failed = events.contains { $0.0 == .pausedDisconnected && $0.1 == epoch } }
            if !failed { usleep(50_000) }
        }
        XCTAssertTrue(failed, "no PAUSED_DISCONNECTED for arming epoch \(epoch): \(q.sync { events.map { "\($0.0)@\($0.1)" } })")
        q.sync { XCTAssertFalse(events.contains { $0.0 == .connected }) }

        // A plain pause afterwards is reported under a different epoch and resets lastPauseReason.
        XCTAssertEqual(gw.lastPauseReason, .probeFailed)
        XCTAssertNil(gw.pause())
        XCTAssertEqual(gw.lastPauseReason, .none)
        q.sync { XCTAssertTrue(events.filter { $0.1 == epoch }.allSatisfy { $0.0 == .pausedDisconnected }) }
    }

    func testDnsHijackAdmissionReportsDnsHijackPauseReasonOverRealFFI() throws {
        // Minimal loopback SOCKS5 server returning fake-ip 198.18.0.1 for every TCP DNS query.
        let serverFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { close(serverFD) }
        var yes: Int32 = 1
        setsockopt(serverFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(serverFD, $0, len) }
        }, 0)
        XCTAssertEqual(Darwin.listen(serverFD, 16), 0)
        XCTAssertEqual(withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(serverFD, $0, &len) }
        }, 0)
        let port = UInt16(bigEndian: addr.sin_port)

        let acceptQueue = DispatchQueue(label: "fake-ip-socks", attributes: .concurrent)
        acceptQueue.async {
            while true {
                let client = Darwin.accept(serverFD, nil, nil)
                if client < 0 { break }
                acceptQueue.async {
                    defer { close(client) }
                    // A sibling probe may already have finished and closed this connection.
                    var one: Int32 = 1
                    guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                        XCTFail("could not protect the test socket from SIGPIPE")
                        return
                    }
                    func readExact(_ count: Int) -> [UInt8]? {
                        var buf = [UInt8](repeating: 0, count: count)
                        var off = 0
                        while off < count {
                            let n = buf.withUnsafeMutableBytes {
                                Darwin.recv(client, $0.baseAddress!.advanced(by: off), count - off, 0)
                            }
                            if n <= 0 { return nil }
                            off += n
                        }
                        return buf
                    }
                    func writeAll(_ bytes: [UInt8]) -> Bool {
                        var off = 0
                        while off < bytes.count {
                            let n = bytes.withUnsafeBytes {
                                Darwin.send(client, $0.baseAddress!.advanced(by: off), bytes.count - off, 0)
                            }
                            if n <= 0 { return false }
                            off += n
                        }
                        return true
                    }
                    guard readExact(3) == [5, 1, 0], writeAll([5, 0]),
                          readExact(10) != nil,
                          writeAll([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]),
                          let lenBytes = readExact(2) else { return }
                    let qlen = Int(lenBytes[0]) << 8 | Int(lenBytes[1])
                    guard var msg = readExact(qlen), msg.count >= 12 else { return }
                    msg[2] |= 0x80
                    msg[3] |= 0x80
                    msg[6] = 0; msg[7] = 1 // ANCOUNT = 1
                    // Pointer to question name (0xC00C), TYPE A, CLASS IN, TTL 60, RDLEN 4, 198.18.0.1
                    msg.append(contentsOf: [0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01,
                                            0x00, 0x00, 0x00, 0x3C, 0x00, 0x04,
                                            198, 18, 0, 1])
                    let replyLen = UInt16(msg.count)
                    _ = writeAll([UInt8(replyLen >> 8), UInt8(replyLen & 0xFF)] + msg)
                }
            }
        }

        let q = DispatchQueue(label: "epoch-hijack")
        var events: [(Gateway.State, UInt64, Gateway.PauseReason)] = []
        let gw = try Gateway(callbackQueue: q) { s, e, r in events.append((s, e, r)) }
        defer { gw.stop() }

        let epoch = try gw.setProxy(ipv4: "127.0.0.1", port: port, user: nil, pass: nil)
        let deadline = Date().addingTimeInterval(10)
        var sawHijack = false
        while Date() < deadline, !sawHijack {
            q.sync {
                sawHijack = events.contains {
                    $0.0 == .pausedDisconnected && $0.1 == epoch && $0.2 == .dnsHijack
                }
            }
            if !sawHijack { usleep(25_000) }
        }
        XCTAssertTrue(sawHijack, "expected .dnsHijack for arming epoch \(epoch): \(q.sync { events })")
        XCTAssertEqual(gw.lastPauseReason, .dnsHijack)
        q.sync { XCTAssertFalse(events.contains { $0.0 == .connected }) }

        // Explicit pause clears the last pause reason.
        XCTAssertNil(gw.pause())
        XCTAssertEqual(gw.lastPauseReason, .none)
    }

    func testProxyAuthRejectionReportsProxyAuthPauseReasonOverRealFFI() throws {
        // Minimal loopback SOCKS5 server rejecting auth method (0xFF).
        let serverFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { close(serverFD) }
        var yes: Int32 = 1
        setsockopt(serverFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(serverFD, $0, len) }
        }, 0)
        XCTAssertEqual(Darwin.listen(serverFD, 16), 0)
        XCTAssertEqual(withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(serverFD, $0, &len) }
        }, 0)
        let port = UInt16(bigEndian: addr.sin_port)

        let acceptQueue = DispatchQueue(label: "auth-reject-socks", attributes: .concurrent)
        acceptQueue.async {
            while true {
                let client = Darwin.accept(serverFD, nil, nil)
                if client < 0 { break }
                acceptQueue.async {
                    defer { close(client) }
                    // A sibling probe may already have finished and closed this connection.
                    var one: Int32 = 1
                    guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                        XCTFail("could not protect the test socket from SIGPIPE")
                        return
                    }
                    var buf = [UInt8](repeating: 0, count: 3)
                    let n = buf.withUnsafeMutableBytes { Darwin.recv(client, $0.baseAddress!, 3, 0) }
                    guard n == 3 else { return }
                    let reply: [UInt8] = [5, 0xFF]
                    _ = reply.withUnsafeBytes { Darwin.send(client, $0.baseAddress!, 2, 0) }
                }
            }
        }

        let q = DispatchQueue(label: "epoch-auth")
        var events: [(Gateway.State, UInt64, Gateway.PauseReason)] = []
        let gw = try Gateway(callbackQueue: q) { s, e, r in events.append((s, e, r)) }
        defer { gw.stop() }

        let epoch = try gw.setProxy(ipv4: "127.0.0.1", port: port, user: nil, pass: nil)
        let deadline = Date().addingTimeInterval(10)
        var sawAuth = false
        while Date() < deadline, !sawAuth {
            q.sync {
                sawAuth = events.contains {
                    $0.0 == .pausedDisconnected && $0.1 == epoch && $0.2 == .proxyAuth
                }
            }
            if !sawAuth { usleep(25_000) }
        }
        XCTAssertTrue(sawAuth, "expected .proxyAuth for arming epoch \(epoch): \(q.sync { events })")
        XCTAssertEqual(gw.lastPauseReason, .proxyAuth)
        q.sync { XCTAssertFalse(events.contains { $0.0 == .connected }) }

        XCTAssertNil(gw.pause())
        XCTAssertEqual(gw.lastPauseReason, .none)
    }
}

/// UX-1: the 剪贴板同步 / 中文输入 pill must not float (clickable) over the guest network scrim
/// across wake verification, initial connect, and real disconnect.
final class BrowserChromeTests: XCTestCase {
    func testPillHiddenUnderGuestNetworkScrimAcrossAllBlockedStates() throws {
        XCTAssertTrue(BrowserChrome.showsControls(vmRunning: true, disconnected: false))
        XCTAssertFalse(BrowserChrome.showsControls(vmRunning: true, disconnected: true))
        XCTAssertFalse(BrowserChrome.showsControls(vmRunning: false, disconnected: false))

        XCTAssertNil(BrowserChrome.networkScrimTitle(for: .none))
        XCTAssertFalse(AccountRuntime.FixedNetworkDisplayState.none.blocksGuestSurface)

        XCTAssertEqual(BrowserChrome.networkScrimTitle(for: .wakeVerifying), WakeVerifyingBanner.message)
        XCTAssertTrue(AccountRuntime.FixedNetworkDisplayState.wakeVerifying.blocksGuestSurface)
        XCTAssertFalse(BrowserChrome.showsControls(vmRunning: true, disconnected: AccountRuntime.FixedNetworkDisplayState.wakeVerifying.blocksGuestSurface))

        XCTAssertEqual(BrowserChrome.networkScrimTitle(for: .connecting), ConnectingBanner.message)
        XCTAssertTrue(AccountRuntime.FixedNetworkDisplayState.connecting.blocksGuestSurface)
        XCTAssertFalse(BrowserChrome.showsControls(vmRunning: true, disconnected: AccountRuntime.FixedNetworkDisplayState.connecting.blocksGuestSurface))

        XCTAssertEqual(BrowserChrome.networkScrimTitle(for: .disconnected), AccountPhase.pausedDisconnected.label)
        XCTAssertTrue(AccountRuntime.FixedNetworkDisplayState.disconnected.blocksGuestSurface)
        XCTAssertFalse(BrowserChrome.showsControls(vmRunning: true, disconnected: AccountRuntime.FixedNetworkDisplayState.disconnected.blocksGuestSurface))

        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/UI/Tabs.swift").standardizedFileURL, encoding: .utf8)
        XCTAssertTrue(src.contains("BrowserChrome.showsControls(vmRunning: rt.vmState == .running, disconnected: rt.showsGuestNetworkScrim)"))
    }
}

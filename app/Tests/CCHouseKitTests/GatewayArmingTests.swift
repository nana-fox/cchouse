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
        XCTAssertTrue(src.contains("arming.callback(state, epoch: epoch)"))
        XCTAssertTrue(src.contains("self.arming.armed(epoch)"))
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

        // A plain pause afterwards is reported under a different epoch.
        XCTAssertNil(gw.pause())
        q.sync { XCTAssertTrue(events.filter { $0.1 == epoch }.allSatisfy { $0.0 == .pausedDisconnected }) }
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

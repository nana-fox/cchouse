import XCTest
@testable import CCHGateway

/// Links the real libcch_gateway.a and exercises the frozen ABI without any network access.
final class GatewayTests: XCTestCase {
    func testStartsPausedAndStops() throws {
        let q = DispatchQueue(label: "t")
        let got = expectation(description: "initial paused state")
        got.assertForOverFulfill = false
        var states: [Gateway.State] = []
        let gw = try Gateway(callbackQueue: q) { s in states.append(s); if s == .pausedDisconnected { got.fulfill() } }
        XCTAssertGreaterThanOrEqual(gw.guestFD, 0)
        wait(for: [got], timeout: 5)
        XCTAssertThrowsError(try gw.setProxy(ipv4: "bad-address.invalid", port: 1, user: nil, pass: nil)) {
            XCTAssertEqual($0 as? Gateway.Failure, .invalid)
        }
        XCTAssertNil(gw.pause())
        gw.stop()
        XCTAssertFalse(gw.isRunning)
        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1", port: 1, user: nil, pass: nil))
        gw.stop() // idempotent
        q.sync {}
        XCTAssertFalse(states.contains(.connected))
    }

    func testGuestFDIsDatagram() throws {
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "t2")) { _ in }
        defer { gw.stop() }
        var type: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(getsockopt(gw.guestFD, SOL_SOCKET, SO_TYPE, &type, &len), 0)
        XCTAssertEqual(type, SOCK_DGRAM)
    }

    func testSetProxyRejectsMismatchedCredentialsAndEmbeddedNulWithoutCrashing() throws {
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "t3")) { _ in }
        defer { gw.stop() }

        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1", port: 1080, user: "alice", pass: nil)) {
            XCTAssertEqual($0 as? Gateway.Failure, .invalid)
        }
        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1", port: 1080, user: nil, pass: "secret")) {
            XCTAssertEqual($0 as? Gateway.Failure, .invalid)
        }
        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1\0bad", port: 1080, user: nil, pass: nil)) {
            XCTAssertEqual($0 as? Gateway.Failure, .invalid)
        }
        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1", port: 1080, user: "alice\0x", pass: "secret")) {
            XCTAssertEqual($0 as? Gateway.Failure, .invalid)
        }
        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1", port: 1080, user: "alice", pass: "sec\0ret")) {
            XCTAssertEqual($0 as? Gateway.Failure, .invalid)
        }
    }
}

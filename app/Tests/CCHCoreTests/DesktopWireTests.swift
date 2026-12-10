import XCTest
@testable import CCHCore

final class DesktopWireTests: XCTestCase {
    let context = DesktopGuest.Context(boot: String(repeating: "1", count: 32),
                                       client: String(repeating: "2", count: 32), generation: 7)

    func testSharedWireVectors() throws {
        let hello = #"{"id":"1","op":"desktop_hello","guestd_boot_id":"11111111111111111111111111111111","client_session_id":"22222222222222222222222222222222","events":["desktop_state","desktop_oauth"]}"#
        let oauth = #"{"event":"desktop_oauth","guestd_boot_id":"11111111111111111111111111111111","client_session_id":"22222222222222222222222222222222","session_generation":7,"app_id":"claude-desktop","instance_id":"33333333333333333333333333333333","stage":"browser_opened"}"#
        let clearance = #"{"id":"19","ok":true,"guestd_boot_id":"11111111111111111111111111111111","client_session_id":"22222222222222222222222222222222","session_generation":7,"quiescence":{"lease_id":"44444444444444444444444444444444","purpose":"backup","state":"clear"}}"#
        let policy = #"{"id":"20","op":"desktop_policy","guestd_boot_id":"11111111111111111111111111111111","client_session_id":"22222222222222222222222222222222","session_generation":7,"policy_generation":1,"allow_launch":false,"allow_install":true,"revoked":[{"app_id":"claude-desktop","app_version":"1:2.0~rc0-1"}]}"#
        let package = #"{"id":"21","op":"desktop_package","guestd_boot_id":"11111111111111111111111111111111","client_session_id":"22222222222222222222222222222222","session_generation":7,"job_id":"55555555555555555555555555555555","lease_id":"66666666666666666666666666666666","kind":"install","app_id":"claude-desktop","policy_generation":1,"app_version":"1:2.0~rc1-1","manifest_sha256":"fd2ee2569423d316e913871ad7b1d56e0a6914813d9196d0209332ef43c99c81","index_serial":1,"index_payload_sha256":"c328502fa5f04bd34232c9d9b353da5a9ab347257e691215c6749eca8642b70f","expires_at":"2026-12-11T00:00:00Z"}"#
        let state = #"{"event":"desktop_state","guestd_boot_id":"11111111111111111111111111111111","client_session_id":"22222222222222222222222222222222","session_generation":7,"policy_generation":1,"device":"ready","session":"ready","resource":"ready","entries":[{"app_id":"claude-desktop","install_state":"absent","run_state":"stopped","has_window":false}]}"#
        let error = #"{"id":"22","ok":false,"code":"invalid_request"}"#

        try assertLine(.hello(boot: context.boot, client: context.client, events: [.state, .oauth]), id: "1", equals: hello)
        try assertLine(.command(context, .policy(generation: 1, allowLaunch: false, allowInstall: true,
                                                 revoked: [.init(id: DesktopGuest.appID, version: "1:2.0~rc0-1")])),
                       id: "20", equals: policy)
        let authorization = DesktopGuest.Authorization(appVersion: "1:2.0~rc1-1",
            manifestDigest: "fd2ee2569423d316e913871ad7b1d56e0a6914813d9196d0209332ef43c99c81",
            indexSerial: 1, indexDigest: "c328502fa5f04bd34232c9d9b353da5a9ab347257e691215c6749eca8642b70f",
            expiresAt: "2026-12-11T00:00:00Z")
        try assertLine(.command(context, .package(job: String(repeating: "5", count: 32),
                                                lease: String(repeating: "6", count: 32),
                                                .install(policy: 1, authorization))), id: "21", equals: package)

        guard case .desktopEvent(let event)? = GuestProtocol.decode(line: bytes(oauth)) else {
            return XCTFail("Missing OAuth event")
        }
        XCTAssertTrue(event.isCurrent(for: context, events: [.state, .oauth]))
        XCTAssertFalse(event.isCurrent(for: context, events: [.state]))
        let reconnect = DesktopGuest.Context(boot: context.boot, client: DesktopGuest.newID(), generation: 7)
        XCTAssertFalse(event.isCurrent(for: reconnect, events: [.state, .oauth]))
        XCTAssertNil(GuestProtocol.decode(line: bytes(String(oauth.dropLast()) + #","url":"https://example.invalid"}"#)))
        XCTAssertNil(GuestProtocol.decode(line: bytes(oauth.replacingOccurrences(of: ":7,", with: ":7e0,"))))

        let quiesce = DesktopGuest.Request.command(context, .quiesce(lease: String(repeating: "4", count: 32), .backup))
        guard case .quiescence(let proof) = try quiesce.reply(body(clearance)).payload else {
            return XCTFail("Missing quiescence response")
        }
        XCTAssertEqual(proof.state, .clear)
        let busy = clearance.replacingOccurrences(of: "\"clear\"", with: "\"busy\"")
        guard case .quiescence(let denial) = try quiesce.reply(body(busy)).payload else {
            return XCTFail("Missing busy lease")
        }
        XCTAssertEqual(denial.state, .busy)
        XCTAssertThrowsError(try quiesce.reply(body(clearance.replacingOccurrences(of: context.boot, with: DesktopGuest.newID()))))
        XCTAssertThrowsError(try quiesce.reply(body(clearance.replacingOccurrences(of: proof.lease, with: DesktopGuest.newID()))))
        guard case .desktopEvent(let changed)? = GuestProtocol.decode(line: bytes(state)),
              case .state(let status) = changed.payload else { return XCTFail("Missing state event") }
        XCTAssertEqual(status.entry?.install, .absent)
        guard case .response("22", false, let failure)? = GuestProtocol.decode(line: bytes(error)) else {
            return XCTFail("Missing error response")
        }
        XCTAssertEqual(failure["code"]?.string, DesktopGuest.Code.invalidRequest.rawValue)
    }

    func testFullRevocationFrameRejectsEquivalentDuplicatesAndOversizedLists() throws {
        func revocation(_ ordinal: Int) -> DesktopRevocation {
            let version = "1" + String(format: "%03d", ordinal) + String(repeating: "a", count: 124)
            return DesktopRevocation(id: DesktopGuest.appID, version: version)
        }
        var items = (0..<256).map(revocation)
        let max = DesktopAppRules.maxInteger
        let widest = DesktopGuest.Context(boot: context.boot, client: context.client, generation: max)
        let id = String(repeating: "x", count: 128)
        func line(_ items: [DesktopRevocation]) throws -> Data {
            try DesktopGuest.Request.command(widest, .policy(generation: max, allowLaunch: false, allowInstall: false,
                                                              revoked: items)).line(id: id)
        }
        XCTAssertEqual(items.first?.version.utf8.count, 128)
        let frame = try line(items)
        XCTAssertEqual(frame.count, 44_685)
        XCTAssertEqual(frame.last, 10)
        XCTAssertFalse(String(decoding: frame, as: UTF8.self).contains("\\u"))
        // Verify the canonical contract vector independently of the host's sorted key order.
        let revoked = items.map {
            #"{"app_id":"\#($0.id)","app_version":"\#($0.version)"}"#
        }.joined(separator: ",")
        let vector = #"{"id":"\#(id)","op":"desktop_policy","guestd_boot_id":"\#(context.boot)","client_session_id":"\#(context.client)","session_generation":\#(max),"policy_generation":\#(max),"allow_launch":false,"allow_install":false,"revoked":[\#(revoked)]}"#
        XCTAssertEqual(DesktopAppRules.digest(bytes(vector)), "20e1c498e3fb836c30b8ee2c2a9b91ac0ce6cc7a10baef8fd67f788e19895629")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: frame) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: bytes(vector)) as? NSDictionary)
        items.append(revocation(256))
        XCTAssertThrowsError(try line(items))
        XCTAssertThrowsError(try line([.init(id: DesktopGuest.appID, version: "1:2.0"),
                                       .init(id: DesktopGuest.appID, version: "01:2.00-0")]))
    }

    private func bytes(_ line: String) -> Data { Data((line + "\n").utf8) }

    private func body(_ line: String) throws -> [String: SendableJSON] {
        let frame = try XCTUnwrap(GuestProtocol.decode(line: bytes(line)))
        guard case .response(_, _, let values) = frame else { throw DesktopGuest.Code.invalidRequest }
        return values
    }

    private func assertLine(_ request: DesktopGuest.Request, id: String, equals vector: String) throws {
        let produced = try request.line(id: id)
        XCTAssertEqual(produced.last, 10)
        let parsed = try JSONSerialization.jsonObject(with: produced) as? NSDictionary
        let expected = try JSONSerialization.jsonObject(with: bytes(vector)) as? NSDictionary
        XCTAssertEqual(parsed, expected)
    }
}

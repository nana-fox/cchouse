import XCTest
@testable import CCHCore

final class DesktopWireTests: XCTestCase {
    let context = DesktopGuest.Context(boot: String(repeating: "1", count: 32),
                                       client: String(repeating: "2", count: 32), generation: 7)

    private var vectors = [String: Data]()

    override func setUpWithError() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../docs/contracts/desktop-wire.tsv").standardizedFileURL
        // Keep the original bytes, including duplicate keys, exponent spelling and LF.
        var data = try Data(contentsOf: url)
        while !data.isEmpty {
            let end = try XCTUnwrap(data.firstIndex(of: 10))
            let row = data[...end]
            let tab = try XCTUnwrap(row.firstIndex(of: 9))
            let name = try XCTUnwrap(String(data: row[..<tab], encoding: .utf8))
            XCTAssertFalse(name.isEmpty || row.contains(13))
            XCTAssertNil(vectors.updateValue(Data(row[(tab + 1)...]), forKey: name), name)
            data = data.dropFirst(row.count)
        }
    }

    private func vector(_ name: String) throws -> Data {
        try XCTUnwrap(vectors[name], name)
    }

    private var hello: DesktopGuest.Request {
        .hello(boot: context.boot, client: context.client, events: [.state, .oauth])
    }

    private func oldBootID() throws -> String {
        let old = try XCTUnwrap(JSONSerialization.jsonObject(with: vector("hello_old_boot")) as? [String: Any])
        return try XCTUnwrap(old["guestd_boot_id"] as? String)
    }

    func testSharedRequests() throws {
        try assertLine(hello, id: "1", equals: vector("hello"))
        try assertLine(.command(context, .policy(generation: 1, allowLaunch: false, allowInstall: true,
                                                 revoked: [.init(id: DesktopGuest.appID, version: "1:2.0~rc0-1")])),
                       id: "20", equals: vector("policy"))
        let authorization = DesktopGuest.Authorization(appVersion: "1:2.0~rc1-1",
            manifestDigest: "fd2ee2569423d316e913871ad7b1d56e0a6914813d9196d0209332ef43c99c81",
            indexSerial: 1, indexDigest: "c328502fa5f04bd34232c9d9b353da5a9ab347257e691215c6749eca8642b70f",
            expiresAt: "2026-12-11T00:00:00Z")
        try assertLine(.command(context, .package(job: String(repeating: "5", count: 32),
                                                lease: String(repeating: "6", count: 32),
                                                .install(policy: 1, authorization))), id: "21", equals: vector("package"))

        XCTAssertFalse(GuestProtocol.desktopLineIsStrict(try vector("hello_duplicate_id")))
    }

    func testOAuthRequiresCurrentSessionAndNegotiation() throws {
        let oauth = try vector("oauth")
        guard case .desktopEvent(let event)? = GuestProtocol.decode(line: oauth) else {
            return XCTFail("Missing OAuth event")
        }
        XCTAssertTrue(event.isCurrent(for: context, events: [.state, .oauth]))
        let capabilities = try XCTUnwrap(body(vector("ping_control_only"))["capabilities"]?.strings)
        XCTAssertEqual(capabilities, [DesktopGuest.controlCapability])
        guard case .hello(let accepted) = try hello.reply(body(vector("hello_no_oauth"))).payload else {
            return XCTFail("Missing hello response")
        }
        XCTAssertEqual(accepted, [.state])
        XCTAssertFalse(event.isCurrent(for: context, events: Set(accepted)))
        let previous = DesktopGuest.Context(boot: try oldBootID(), client: context.client, generation: context.generation)
        XCTAssertFalse(event.isCurrent(for: previous, events: [.state, .oauth]))
        let reconnect = DesktopGuest.Context(boot: context.boot, client: DesktopGuest.newID(), generation: 7)
        XCTAssertFalse(event.isCurrent(for: reconnect, events: [.state, .oauth]))
        let leaked = String(decoding: oauth.dropLast(2), as: UTF8.self) + #","url":"https://example.invalid"}"# + "\n"
        XCTAssertNil(GuestProtocol.decode(line: Data(leaked.utf8)))
        XCTAssertNil(GuestProtocol.decode(line: try vector("oauth_exponent")))
    }

    func testClearanceRequiresMatchingLeaseAndBoot() throws {
        let clearance = String(decoding: try vector("clearance"), as: UTF8.self)
        let quiesce = DesktopGuest.Request.command(context, .quiesce(lease: String(repeating: "4", count: 32), .backup))
        guard case .quiescence(let proof) = try quiesce.reply(body(vector("clearance"))).payload else {
            return XCTFail("Missing quiescence response")
        }
        XCTAssertEqual(proof.state, .clear)
        let busy = clearance.replacingOccurrences(of: "\"clear\"", with: "\"busy\"")
        guard case .quiescence(let denial) = try quiesce.reply(body(Data(busy.utf8))).payload else {
            return XCTFail("Missing busy lease")
        }
        XCTAssertEqual(denial.state, .busy)
        let stale = clearance.replacingOccurrences(of: context.boot, with: try oldBootID())
        let mismatched = clearance.replacingOccurrences(of: proof.lease, with: DesktopGuest.newID())
        XCTAssertThrowsError(try quiesce.reply(body(Data(stale.utf8))))
        XCTAssertThrowsError(try quiesce.reply(body(Data(mismatched.utf8))))
    }

    func testStateAndError() throws {
        guard case .desktopEvent(let changed)? = GuestProtocol.decode(line: try vector("state")),
              case .state(let status) = changed.payload else { return XCTFail("Missing state event") }
        XCTAssertEqual(status.entry?.install, .absent)
        guard case .response("22", false, let failure)? = GuestProtocol.decode(line: try vector("error")) else {
            return XCTFail("Missing error response")
        }
        XCTAssertEqual(failure["code"]?.string, DesktopGuest.Code.invalidRequest.rawValue)
    }

    func testFrameBudgetIncludesLF() throws {
        for name in ["hello", "oauth"] {
            let original = try vector(name)
            var line = Data(repeating: 32, count: 65_536 - original.count) + original
            XCTAssertTrue(GuestProtocol.desktopLineIsStrict(line))
            XCTAssertTrue(GuestProtocol.desktopLineIsStrict(line.dropLast()))
            if name == "oauth" { XCTAssertNotNil(GuestProtocol.decode(line: line)) }
            line.insert(32, at: 0)
            XCTAssertFalse(GuestProtocol.desktopLineIsStrict(line))
            XCTAssertFalse(GuestProtocol.desktopLineIsStrict(line.dropLast()))
            if name == "oauth" { XCTAssertNil(GuestProtocol.decode(line: line)) }
        }
    }

    func testRevocationComparison() throws {
        struct Versions: Decodable { let equal, ascending: [String] }
        let versions = try JSONDecoder().decode(Versions.self, from: vector("versions"))
        let pair = versions.equal.map { DesktopRevocation(id: DesktopGuest.appID, version: $0) }
        XCTAssertEqual(pair.count, 2)
        let first = try XCTUnwrap(pair.first)
        XCTAssertTrue(first.matches(id: DesktopGuest.appID, version: try XCTUnwrap(pair.last).version))
        let duplicate = DesktopGuest.Request.command(context, .policy(generation: 1, allowLaunch: false,
                                                                      allowInstall: true, revoked: pair))
        XCTAssertThrowsError(try duplicate.line(id: "20"))
        XCTAssertEqual(versions.ascending.count, 4)
        for (a, b) in zip(versions.ascending, versions.ascending.dropFirst()) {
            XCTAssertLessThan(try XCTUnwrap(DebianVersion(a)), try XCTUnwrap(DebianVersion(b)))
            XCTAssertFalse(DesktopRevocation(id: DesktopGuest.appID, version: a).matches(id: DesktopGuest.appID, version: b))
        }
    }

    func testFullRevocationFrameAndOversizedLists() throws {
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
        XCTAssertEqual(DesktopGuest.maxPolicyFrame, 44_685)
        XCTAssertEqual(frame.count, 44_685)
        XCTAssertEqual(frame.last, 10)
        XCTAssertFalse(String(decoding: frame, as: UTF8.self).contains("\\u"))
        // Verify the canonical contract vector independently of the host's sorted key order.
        let full = try vector("policy_full")
        XCTAssertEqual(full.count, 44_685)
        XCTAssertEqual(DesktopAppRules.digest(full), "20e1c498e3fb836c30b8ee2c2a9b91ac0ce6cc7a10baef8fd67f788e19895629")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: frame) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: full) as? NSDictionary)
        items.append(revocation(256))
        XCTAssertThrowsError(try line(items))
        // Isolate the item limit from the independent frame length limit.
        let short = (0...256).map { DesktopRevocation(id: DesktopGuest.appID, version: String($0)) }
        XCTAssertNoThrow(try line(Array(short.prefix(256))))
        XCTAssertThrowsError(try line(short))
    }

    private func body(_ line: Data) throws -> [String: SendableJSON] {
        let frame = try XCTUnwrap(GuestProtocol.decode(line: line))
        guard case .response(_, _, let values) = frame else { throw DesktopGuest.Code.invalidRequest }
        return values
    }

    private func assertLine(_ request: DesktopGuest.Request, id: String, equals vector: Data) throws {
        let produced = try request.line(id: id)
        XCTAssertEqual(produced.last, 10)
        let parsed = try JSONSerialization.jsonObject(with: produced) as? NSDictionary
        let expected = try JSONSerialization.jsonObject(with: vector) as? NSDictionary
        XCTAssertEqual(parsed, expected)
    }
}

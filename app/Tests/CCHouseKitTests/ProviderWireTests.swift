import CCHCore
import Darwin
import XCTest
@testable import CCHouseKit

@MainActor
final class ProviderWireTests: XCTestCase {
    typealias Manage = GuestPluginProtocol.Management
    private let instance = String(repeating: "a", count: 32)
    private var valid: String {
        #"{"id":"1","ok":true,"body":{"complete":true,"total":1,"revision":"\#(instance)","models":"unknown","providers":[{"id":"\#(instance)","name":"Claude Code","kind":"subscription","source":"discovered","enabled":true,"model_count":null}]}}"#
    }

    func testStrictProviderReplyAndCapability() throws {
        var ping: GuestChannel.Body = ["guestd_boot_id": .string(instance)]
        for host in [false, true] {
            for management in [false, true] {
                let names = (host ? ["plugin_host"] : []) + (management ? ["plugin_manage_v1"] : [])
                ping["capabilities"] = .array(names.map(SendableJSON.string))
                XCTAssertEqual(GuestPluginProtocol.Peer(ping)?.supportsManagement, host && management)
            }
        }
        let result = try Manage.decode(Data(valid.utf8), id: "1")
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.providers.count, 1)
        XCTAssertNil(result.providers.first?.modelCount)
        for (from, to) in [
            ("Claude Code", "user@example.invalid"), ("Claude Code", "sk-test-hidden"),
            ("Claude Code", "自定义服务 01"), ("subscription", "host.invalid"),
            ("null", "false"), ("null", "0.0"), ("null", "-1"), ("null", "2147483648"),
            ("null", #"1,"model_count":null"#), ("true", "1"), (#""total":1"#, #""total":2"#),
            (#","model_count":null"#, ""), ("null", #"0,"key":"secret""#),
            (#","enabled":true"#, ""), (#","source":"discovered""#, ""), (#","kind":"subscription""#, ""),
            (#""enabled":true"#, #""enabled":1"#), (#""enabled":true"#, #""enabled":null"#),
            ("discovered", "mail"), ("null", String(repeating: " ", count: 65536) + "0")
        ] {
            let bytes = Data(valid.replacingOccurrences(of: from, with: to).utf8)
            XCTAssertThrowsError(try Manage.decode(bytes, id: "1"))
        }
        XCTAssertThrowsError(try Manage.decode(Data(valid.utf8), id: "2"))
        XCTAssertThrowsError(try Manage(pluginID: "bad/id", instanceID: instance, action: .inspect).line(id: "1"))
    }

    func testClaudeSubscriptionUsesTheCompleteDirectoryAndBuiltInIdentity() throws {
        func status(_ json: String) throws -> String? {
            ProviderDisplay(directory: try Manage.decode(Data(json.utf8), id: "1")).subscriptionTitle
        }
        XCTAssertEqual(try status(valid), "已识别 Claude 订阅")
        XCTAssertEqual(try status(valid.replacingOccurrences(of: "null", with: "0")), "已识别 Claude 订阅")
        for (from, to) in [
            ("subscription", "api"), ("subscription", "other"), ("discovered", "configured"),
            ("Claude Code", "ChatGPT"), ("Claude Code", "Claude Code 2"),
            (#""enabled":true"#, #""enabled":false"#)
        ] {
            XCTAssertEqual(try status(valid.replacingOccurrences(of: from, with: to)), "未识别到 Claude 订阅", to)
        }
        // A failed probe can return an old Claude row alongside complete=false.
        XCTAssertEqual(try status(valid.replacingOccurrences(of: #""complete":true"#, with: #""complete":false"#)),
                       "暂时无法识别")
        var frame = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(valid.utf8)) as? [String: Any])
        var body = try XCTUnwrap(frame["body"] as? [String: Any])
        let claude = try XCTUnwrap((body["providers"] as? [[String: Any]])?.first)
        var rows = (0..<32).map { i in
            ["id": String(format: "%032x", i), "name": "Claude Code", "source": "configured",
             "kind": "api", "enabled": true, "model_count": 3] as [String: Any]
        }
        func check(total: Int, expected: String) throws {
            body["total"] = total
            body["providers"] = rows
            frame["body"] = body
            let data = try JSONSerialization.data(withJSONObject: frame)
            XCTAssertEqual(try status(String(decoding: data, as: UTF8.self)), expected)
        }
        try check(total: 32, expected: "未识别到 Claude 订阅")
        try check(total: 33, expected: "暂时无法识别")
        rows[31] = claude
        try check(total: 32, expected: "已识别 Claude 订阅")
        try check(total: 33, expected: "暂时无法识别")
    }

    func testControlRoundTripAndOldPackage() async throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail() }
        let guest = GuestChannel(writer: SerialFDWriter(fd: fds[0], generation: 1))
        defer { guest.close(); close(fds[0]); close(fds[1]) }
        let request = Manage(pluginID: "magpie", instanceID: instance, action: .recheck)
        for id in ["1", "2", "3"] {
            let task = Task { try await guest.providers(request, admit: { true }) }
            await Task.yield()
            for _ in 0..<100 where !guest.hasPendingRequests { try await Task.sleep(for: .milliseconds(5)) }
            var poller = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 1000) == 1 else { return XCTFail("missing request") }
            var bytes = [UInt8](repeating: 0, count: 16384)
            let n = read(fds[1], &bytes, bytes.count)
            XCTAssertTrue(n > 0 && Data(bytes.prefix(max(0, n))) == (try? request.line(id: id)))
            if id == "1" {
                guest.handle(Data(valid.utf8))
                let answer = try await task.value
                XCTAssertEqual(answer.providers.first?.name, "Claude Code")
            } else {
                let code = id == "2" ? "unsupported" : "sk-test-hidden"
                guest.handle(Data(#"{"id":"\#(id)","ok":false,"code":"\#(code)","error":"\#(code)"}"#.utf8))
                do { _ = try await task.value; XCTFail("accepted error") }
                catch { XCTAssertEqual(error as? Manage.Failure, id == "2" ? .unsupported : .unavailable) }
            }
            XCTAssertFalse(guest.hasPendingRequests)
        }
    }

    func testReentryWaitsForCommittedReadWithoutConsumingNextDeadline() async throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail() }
        let guest = GuestChannel(writer: SerialFDWriter(fd: fds[0], generation: 1))
        defer { guest.close(); close(fds[0]); close(fds[1]) }
        let request = Manage(pluginID: "magpie", instanceID: instance, action: .recheck)
        let prior = Task { try await guest.providers(request, admit: { true }) }
        var poller = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
        var bytes = [UInt8](repeating: 0, count: 16384)
        for _ in 0..<100 where !guest.hasPendingRequests { try await Task.sleep(for: .milliseconds(5)) }
        guard poll(&poller, 1, 1000) == 1 else { return XCTFail() }
        XCTAssertGreaterThan(read(fds[1], &bytes, bytes.count), 0)
        prior.cancel()
        let next = Task { try await guest.providers(request, timeout: 0.25, admit: { true }) }
        try await Task.sleep(for: .milliseconds(310))
        XCTAssertEqual(poll(&poller, 1, 0), 0)
        guest.handle(Data(valid.utf8))
        _ = await prior.result
        for _ in 0..<100 where !guest.hasPendingRequests { try await Task.sleep(for: .milliseconds(5)) }
        guard poll(&poller, 1, 1000) == 1 else { return XCTFail() }
        XCTAssertGreaterThan(read(fds[1], &bytes, bytes.count), 0)
        guest.handle(Data(valid.replacingOccurrences(of: #""id":"1""#, with: #""id":"2""#).utf8))
        let answer = try await next.value
        XCTAssertEqual(answer.providers.count, 1)
    }

    func testConsoleAndProviderQueriesShareOneQueueAndIndependentDeadlines() async throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail() }
        let guest = GuestChannel(writer: SerialFDWriter(fd: fds[0], generation: 1))
        defer { guest.close(); close(fds[0]); close(fds[1]) }
        func receive(_ action: String) async throws {
            for _ in 0..<100 where !guest.hasPendingRequests { try await Task.sleep(for: .milliseconds(5)) }
            var poller = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 1000) == 1 else { return XCTFail("missing request") }
            var bytes = [UInt8](repeating: 0, count: 16384)
            let n = read(fds[1], &bytes, bytes.count)
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(bytes.prefix(max(0, n)))) as? [String: Any])
            XCTAssertEqual(obj["action"] as? String, action)
        }
        func stillWaiting(_ duration: Duration) async throws {
            try await Task.sleep(for: duration)
            var poller = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
            XCTAssertEqual(poll(&poller, 1, 0), 0, "second request sent before first response")
        }
        let request = Manage(pluginID: "magpie", instanceID: instance, action: .recheck)
        let prior = Task { try await guest.providers(request, admit: { true }) }
        try await receive("recheck")
        let console = Task { try await guest.openPluginConsole(instance, timeout: 1, admit: { true }) }
        try await stillWaiting(.milliseconds(1100))
        guest.handle(Data(valid.utf8))
        _ = try await prior.value
        try await receive("console")
        let inspect = Manage(pluginID: "magpie", instanceID: instance, action: .inspect)
        let next = Task { try await guest.providers(inspect, timeout: 0.25, admit: { true }) }
        try await stillWaiting(.milliseconds(310))
        guest.handle(Data(#"{"id":"2","ok":true}"#.utf8))
        try await console.value
        try await receive("inspect")
        guest.handle(Data(valid.replacingOccurrences(of: #""id":"1""#, with: #""id":"3""#).utf8))
        _ = try await next.value
        XCTAssertFalse(guest.hasPendingRequests)
    }

    func testQueuedTimeoutDoesNotCommitAfterRecovery() async throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail() }
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        let guest = GuestChannel(writer: writer)
        defer { guest.close(); close(fds[0]); close(fds[1]) }
        let gate = DispatchSemaphore(value: 0)
        writer.afterPendingWrites { _ = gate.wait(timeout: .now() + 2) }
        let request = Manage(pluginID: "magpie", instanceID: instance, action: .inspect)
        do { _ = try await guest.providers(request, timeout: 0.05, admit: { true }); XCTFail() }
        catch { XCTAssertFalse(guest.hasPendingRequests) }
        gate.signal()
        await withCheckedContinuation { continuation in writer.afterPendingWrites { continuation.resume() } }
        var poller = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&poller, 1, 50), 0)
    }
}

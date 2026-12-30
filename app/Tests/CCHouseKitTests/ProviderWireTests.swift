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
            ("discovered", "mail"), ("null", String(repeating: " ", count: 65536) + "0")
        ] {
            let bytes = Data(valid.replacingOccurrences(of: from, with: to).utf8)
            XCTAssertThrowsError(try Manage.decode(bytes, id: "1"))
        }
        XCTAssertThrowsError(try Manage.decode(Data(valid.utf8), id: "2"))
        XCTAssertThrowsError(try Manage(pluginID: "bad/id", instanceID: instance, action: .inspect).line(id: "1"))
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

    func testConsoleDoesNotWaitForDirectoryAndOnlyAcceptsItsOwnReply() async throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail() }
        let guest = GuestChannel(writer: SerialFDWriter(fd: fds[0], generation: 1))
        defer { guest.close(); close(fds[0]); close(fds[1]) }
        let request = Manage(pluginID: "magpie", instanceID: instance, action: .inspect)
        let directory = Task { try await guest.providers(request, admit: { true }) }
        for _ in 0..<100 where !guest.hasPendingRequests { try await Task.sleep(for: .milliseconds(5)) }
        let web = GuestPluginProtocol.Web(instanceID: instance)
        var poller = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
        var bytes = [UInt8](repeating: 0, count: 2048)
        guard poll(&poller, 1, 1000) == 1 else { return XCTFail() }
        XCTAssertGreaterThan(read(fds[1], &bytes, bytes.count), 0)
        let open = Task { try await guest.openConsole(web, admit: { true }) }
        for _ in 0..<100 where poll(&poller, 1, 0) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        guard poll(&poller, 1, 0) == 1 else { return XCTFail("blocked behind directory") }
        let n = read(fds[1], &bytes, bytes.count)
        XCTAssertEqual(Data(bytes.prefix(max(0, n))), try web.line(id: "2"))
        guest.handle(Data(#"{"id":"2","ok":false,"code":"unsupported"}"#.utf8))
        do { try await open.value; XCTFail() }
        catch { XCTAssertEqual(error as? GuestPluginProtocol.Web.Failure, .unsupported) }
        guest.handle(Data(valid.utf8))
        _ = try await directory.value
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

import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

@MainActor
final class PluginLoopbackProxyTests: XCTestCase {
    private static let id = "hello-http"
    private static let route = PluginLoopbackProxy.GuestRoute(bootID: String(repeating: "a", count: 32),
                                                               instanceID: String(repeating: "b", count: 32), generation: 1)

    private struct Fixture: Sendable {
        let proxy: PluginLoopbackProxy
        let gate: NetGate
        let credential: PluginCredential

        func client() throws -> PluginSocket {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw PluginSocket.Failure.io }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_port = credential.hostPort.bigEndian
            address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { close(fd); throw PluginSocket.Failure.io }
            return try PluginSocket(fd)
        }

        func write(_ client: PluginSocket, method: String = "GET", path: String = "/v1/hello-http",
                   authenticate: Bool = true, extra: String = "", body: String = "") throws {
            let auth = authenticate ? "Authorization: Bearer \(credential.token)\r\n" : ""
            try client.write(Data("\(method) \(path) HTTP/1.1\r\nHost: localhost:\(credential.hostPort)\r\n\(auth)\(extra)\r\n\(body)".utf8))
        }
    }

    private func fixture(holdDial: HeldDial? = nil, accountProxy: PluginLoopbackProxy? = nil,
                         _ upstream: @escaping @Sendable (PluginSocket, PluginSocketReader, String, [PluginHTTP.Header]) throws -> Void) throws -> Fixture {
        let manifest = try PluginManifest.decode(Data(#"""
        {
          "schema":0,"id":"hello-http","name":"Hello HTTP","version":"0.1.0","arch":"linux-arm64",
          "entry":"bin/hello-http","health":{"path":"/healthz"},"capabilities":["http","sse"],
          "http":{"methods":["GET","HEAD","POST"],"path_prefixes":["/v1/"],
                  "response_types":["text/plain","text/event-stream"],"extra_request_headers":["x-hello"]}
        }
        """#.utf8))
        let port = try PluginSocket.bindLoopback(port: 0)
        let credential = try PluginCredential(instance: UUID(), plugin: Self.id, port: port.port)
        port.socket.close()
        let connect: PluginLoopbackProxy.Connect = { complete in
            if let holdDial { holdDial.complete = complete; return }
            var fds: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { complete(nil); return }
            let guest = try? PluginSocket(fds[1])
            complete(.init(fds[0]))
            guard let guest else { return }
            Thread.detachNewThread {
                do {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                    let reader = PluginSocketReader(guest)
                    let handshake = try reader.line(limit: 1024, by: deadline, exact: true)
                    let object = try JSONSerialization.jsonObject(with: handshake) as? [String: Any]
                    XCTAssertEqual(object?["plugin_id"] as? String, "hello-http")
                    XCTAssertEqual(object?["guestd_boot_id"] as? String, String(repeating: "a", count: 32))
                    XCTAssertEqual(object?["instance_id"] as? String, String(repeating: "b", count: 32))
                    XCTAssertFalse(handshake.contains(Data("cchp_".utf8)))
                    try guest.write(Data("{\"ok\":true}\n".utf8))
                    let line = try reader.httpLine(limit: 1024, by: deadline)
                    let headers = try reader.headers(budget: 1024, by: deadline)
                    try upstream(guest, reader, String(decoding: line, as: UTF8.self), headers)
                } catch {
                    // Revocation and incomplete test requests can close the fixture at any stage.
                }
            }
        }
        let proxy = accountProxy ?? PluginLoopbackProxy(connect: connect)
        accountProxy?.connectForTests = connect
        let gate = NetGate()
        gate.onRevocation { [weak proxy] in proxy?.setNetwork(nil) }
        XCTAssertTrue(proxy.updateListeners([Self.id: .init(credential: credential, policy: manifest.http)]).isEmpty)
        proxy.setGuests([Self.id: Self.route])
        let generation = gate.open()
        gate.publish(ifCurrent: generation) { proxy.setNetwork(generation) }
        return Fixture(proxy: proxy, gate: gate, credential: credential)
    }

    private nonisolated static func readAll(_ socket: PluginSocket) throws -> String {
        var received = Data()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while true {
            let data = try socket.receive(upTo: 4096, by: deadline)
            if data.isEmpty { return String(decoding: received, as: UTF8.self).lowercased() }
            received.append(data)
        }
    }

    func test503AttributionUsesAuthenticatedResponsePathOnly() async throws {
        let fixture = try fixture { socket, _, _, _ in
            try socket.write(Data("HTTP/1.1 503 Busy\r\nContent-Type: text/plain\r\nX-CCHouse-Reason: offline\r\nContent-Length: 4\r\n\r\nbusy".utf8))
        }
        defer { fixture.proxy.closeAll() }
        func get(_ authenticated: Bool = true) async throws -> String {
            let client = try fixture.client()
            try fixture.write(client, path: "/v1/models", authenticate: authenticated, extra: "Connection: close\r\n")
            return try await Task.detached { try Self.readAll(client) }.value
        }
        let upstream = try await get()
        XCTAssertTrue(upstream.hasPrefix("http/1.1 503 ") && upstream.hasSuffix("busy"))
        XCTAssertFalse(upstream.contains(PluginHTTP.Unavailable.header))
        XCTAssertEqual(fixture.proxy.incident(Self.id)?.reason, .upstream)
        fixture.proxy.setGuests([:])
        let denied = try await get(false)
        XCTAssertTrue(denied.hasPrefix("http/1.1 401 "))
        XCTAssertFalse(denied.contains(PluginHTTP.Unavailable.header))
        XCTAssertEqual(fixture.proxy.incident(Self.id)?.reason, .upstream)
        for reason in [PluginHTTP.Unavailable.inactive, .switching, .stopped, .offline] {
            if reason == .stopped { fixture.gate.close() }
            fixture.proxy.setGuests([:], unavailable: reason == .offline ? .inactive : reason)
            let local = try await get()
            XCTAssertTrue(local.hasPrefix("http/1.1 503 "))
            XCTAssertTrue(local.contains("x-cchouse-reason: " + reason.rawValue))
            XCTAssertEqual(fixture.proxy.incident(Self.id)?.reason, reason)
            XCTAssertEqual(fixture.proxy.incident(Self.id)?.stage, .models)
        }
    }

    func testValidationDeadlineAndModelSelection() async throws {
        let fixture = try fixture { _, _, _, _ in Thread.sleep(forTimeInterval: 0.4) }
        defer { fixture.proxy.closeAll() }
        let revision = try XCTUnwrap(fixture.proxy.revision(for: fixture.credential))
        let test = PluginConnectionTest(credential: fixture.credential, proxy: fixture.proxy, revision: revision)
        do {
            _ = try await test.request(deadline: .now + .milliseconds(100))
            XCTFail("hung list accepted")
        } catch PluginConnectionTest.Failure.timeout {}
        let models = Data(#"{"data":[{"id":"claude-opus-4-5"},{"id":"gateway/claude-sonnet-5-1"}]}"#.utf8)
        XCTAssertEqual(try PluginConnectionTest.chooseModel(models), "gateway/claude-sonnet-5-1")
        for (older, newer) in [("claude-sonnet-4-20250514", "claude-sonnet-4-5"),
                               ("claude-3-5-sonnet-20241022", "claude-sonnet-4.5"),
                               ("claude-3-sonnet-20240229", "claude-3-5-sonnet-20241022")] {
            for pair in [[newer, older], [older, newer]] {
                let list = try JSONSerialization.data(withJSONObject: ["data": pair.map { ["id": $0] }])
                XCTAssertEqual(try PluginConnectionTest.chooseModel(list), newer)
            }
        }
        let capped = PluginTestService.answer.replacingOccurrences(of: "end_turn", with: "max_tokens")
        XCTAssertThrowsError(try PluginConnectionTest.verifyAnswer(Data(capped.utf8)))
        try PluginConnectionTest.verifyAnswer(Data(capped.replacingOccurrences(of: #""1""#, with: #""OK""#).utf8))
    }

    func testKeepAliveAuthenticatesEachRequestAndStripsBothDirections() async throws {
        let fixture = try fixture { socket, _, _, fields in
            let names = Set(fields.map(\.name))
            XCTAssertTrue(names.isDisjoint(with: ["authorization", "cookie", "x-api-key", "x-real-ip"]))
            XCTAssertEqual(fields.first(where: { $0.name == "host" })?.ascii, "localhost")
            XCTAssertEqual(fields.first(where: { $0.name == "x-hello" })?.ascii, "hello-http")
            try socket.write(Data(("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n" +
                "Connection: X-Private-Hop\r\nX-Private-Hop: drop\r\nSet-Cookie: drop\r\nLocation: drop\r\nTrailer: X-Private\r\n\r\n" +
                "2\r\nok\r\n0\r\nX-Private: drop\r\n\r\n").utf8))
        }
        defer { fixture.proxy.closeAll() }
        try await Task.detached {
            let client = try fixture.client()
            try fixture.write(client, extra: "Cookie: discard\r\nx-api-key: discard\r\nx-hello: hello-http\r\n")
            let reader = PluginSocketReader(client)
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            let status = try reader.httpLine(limit: 128, by: deadline)
            XCTAssertTrue(status.starts(with: "HTTP/1.1 200 ".utf8))
            let headers = try reader.headers(budget: 1024, by: deadline)
            XCTAssertTrue(Set(headers.map(\.name)).isDisjoint(with: ["set-cookie", "location", "x-private-hop", "trailer"]))
            XCTAssertEqual(headers.first(where: { $0.name == "cache-control" })?.ascii, "no-store")
            let body = try reader.readExactly(12, by: deadline)
            XCTAssertEqual(body, Data("2\r\nok\r\n0\r\n\r\n".utf8))

            try fixture.write(client, method: "HEAD", authenticate: false)
            let response = try Self.readAll(client)
            XCTAssertTrue(response.hasPrefix("http/1.1 401 "))
            XCTAssertTrue(response.contains("www-authenticate: bearer\r\n"))
            XCTAssertTrue(response.hasSuffix("\r\n\r\n"))
            XCTAssertFalse(response.contains("content-length:"))
            XCTAssertFalse(response.contains("transfer-encoding:"))
        }.value
    }

    func testRejectsAmbiguousAndDisallowedRequests() async throws {
        let fixture = try fixture { _, _, _, _ in XCTFail("Rejected request reached the guest") }
        defer { fixture.proxy.closeAll() }
        try await Task.detached {
            let cases: [(String, String, String, String)] = [
                ("POST", "/v1/hello-http", "Content-Length: 0\r\nTransfer-Encoding: chunked\r\n", "400"),
                ("POST", "/v1/hello-http", "Content-Length: 0\r\nContent-Length: 0\r\n", "400"),
                ("GET", "/v1/hello-http", "Host: localhost\r\n", "421"),
                ("GET", "/v1/hello-http", "X-Hello: folded\r\n continued\r\n", "400"),
                ("GET", "/v1/hello-http", "X-Hello: bare\rreturn\r\n", "400"),
                ("GET", "/v1/hello-http", "Connection: X-Hello\r\n", "400"),
                ("GET", "/v1/hello-http", "Origin: http://localhost\r\n", "403"),
                ("GET", "/v1/hello-http", "Sec-Fetch-Site: same-origin\r\n", "403"),
                ("GET", "/v1/%2e/hello-http", "", "400"),
                ("GET", "/v1/hello-http?value=%Q9", "", "400"),
                ("GET", "http://localhost/v1/hello-http", "", "400")
            ]
            for (method, path, headers, expected) in cases {
                let client = try fixture.client()
                try fixture.write(client, method: method, path: path, extra: headers)
                let response = try Self.readAll(client)
                XCTAssertTrue(response.hasPrefix("http/1.1 \(expected) "))
                XCTAssertFalse(response.contains("hello-http"))
                XCTAssertFalse(response.contains("cchp_"))
            }
            let client = try fixture.client()
            try fixture.write(client, extra: "Transfer-Encoding: chunked\r\n", body: "0\r\nX-Hello: trailer\r\n\r\n")
            let response = try Self.readAll(client)
            XCTAssertTrue(response.hasPrefix("http/1.1 400 "))
        }.value
    }

    func test204BeforeHEADAndNoBodyOrTrailers() async throws {
        let fixture = try fixture { socket, _, line, _ in
            let response: String
            if line.contains("/length") { response = "204 No Content\r\nContent-Length: 0\r\n\r\n" }
            else if line.contains("/transfer") { response = "204 No Content\r\nTransfer-Encoding: chunked\r\n\r\n" }
            else if line.contains("/head") { response = "200 OK\r\nContent-Length: 99\r\n\r\nextra" }
            else { response = "204 No Content\r\n\r\nextra" }
            try socket.write(Data("HTTP/1.1 \(response)".utf8))
        }
        defer { fixture.proxy.closeAll() }
        try await Task.detached {
            for method in ["GET", "HEAD"] {
                for path in ["length", "transfer", "ok"] {
                    let client = try fixture.client()
                    try fixture.write(client, method: method, path: "/v1/\(path)", extra: "Connection: close\r\n")
                    let response = try Self.readAll(client)
                    XCTAssertTrue(response.hasPrefix(path == "ok" ? "http/1.1 204 " : "http/1.1 502 "))
                    if path == "ok" || method == "HEAD" { XCTAssertTrue(response.hasSuffix("\r\n\r\n")) }
                    XCTAssertFalse(response.contains("extra"))
                }
            }
            let client = try fixture.client()
            try fixture.write(client, method: "HEAD", path: "/v1/head", extra: "Connection: close\r\n")
            let response = try Self.readAll(client)
            XCTAssertTrue(response.contains("content-length: 99\r\n"))
            XCTAssertTrue(response.hasSuffix("\r\n\r\n"))
        }.value
    }

    func testLostDesktopHelloPreservesSSEUntilStreamEnds() async throws {
        let desktop = try DesktopPackageRecoveryTests.Fixture(fixed: true)
        defer { desktop.close() }
        let rt = desktop.runtime
        desktop.ping(capabilities: [DesktopGuest.controlCapability], build: nil)
        _ = try await desktop.guest.request("desktop_hello")
        let upstream = PublishedSocket()
        let service = try fixture(accountProxy: rt.plugins.proxy) { socket, _, _, _ in
            try socket.write(Self.sseHead)
            upstream.set(socket)
        }
        defer { service.proxy.closeAll() }
        let client = try service.client()
        defer { client.close() }
        try service.write(client, extra: "Connection: close\r\n")
        let guest = try await Task.detached { try upstream.get() }.value
        let reader = PluginSocketReader(client)
        let deadline = ContinuousClock.now + .seconds(2)
        _ = try reader.httpLine(limit: 128, by: deadline)
        _ = try reader.headers(budget: 1024, by: deadline)
        func verifyStream() throws {
            XCTAssertTrue(desktop.channel.isConnected)
            XCTAssertTrue(service.proxy.forwarding(Self.id))
            let bytes = Data("data: more\n\n".utf8)
            try guest.write(bytes)
            let by = ContinuousClock.now + .seconds(1)
            let size = try PluginHTTP.chunkSize(reader.httpLine(limit: 128, by: by))
            XCTAssertEqual(try reader.readExactly(size, by: by), bytes)
            _ = try reader.httpLine(limit: 128, by: by)
        }
        func awaitDecision() async throws {
            let limit = ContinuousClock.now + .seconds(5)
            while desktop.channel.isConnected && !rt.desktopApps.handshakeFailed && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try verifyStream()
        try await awaitDecision()
        try verifyStream()
        XCTAssertTrue(rt.desktopApps.handshakeFailed)
        // An admitted stream still vetoes retry when a short control RPC overlaps it.
        desktop.channel.send(.claudeStatus)
        let other = try await desktop.guest.request("claude_status")
        rt.desktopApps.retryHandshake()
        try await awaitDecision()
        XCTAssertTrue(rt.desktopApps.handshakeFailed)
        XCTAssertEqual(rt.desktopApps.attempts, 0)
        let id = try XCTUnwrap(other["id"]?.string)
        desktop.channel.handle(try JSONSerialization.data(withJSONObject: ["id": id, "ok": true]))
        try verifyStream()
        guest.close()
        _ = try Self.readAll(client)
        rt.desktopApps.retryHandshake()
        try await awaitDecision()
        XCTAssertFalse(desktop.channel.isConnected)
        XCTAssertFalse(service.proxy.forwarding(Self.id))
    }

    func testRealControlDisconnectStillClosesSSE() async throws {
        let desktop = try DesktopPackageRecoveryTests.Fixture(fixed: true)
        defer { desktop.close() }
        let upstream = PublishedSocket()
        let service = try fixture(accountProxy: desktop.runtime.plugins.proxy) { socket, _, _, _ in
            try socket.write(Self.sseHead)
            upstream.set(socket)
        }
        defer { service.proxy.closeAll() }
        let client = try service.client()
        defer { client.close() }
        try service.write(client)
        let guest = try await Task.detached { try upstream.get() }.value
        let reader = PluginSocketReader(client)
        let deadline = ContinuousClock.now + .seconds(2)
        _ = try reader.httpLine(limit: 128, by: deadline)
        _ = try reader.headers(budget: 1024, by: deadline)
        XCTAssertFalse(service.proxy.withdrawGuestsIfIdle())
        desktop.channel.dropConnection()
        let by = ContinuousClock.now + .seconds(1)
        XCTAssertFalse(service.proxy.forwarding(Self.id))
        XCTAssertTrue(try client.receive(upTo: 512, by: by).isEmpty)
        XCTAssertTrue(try guest.receive(upTo: 512, by: by).isEmpty)
    }

    func testAccountRevocationClosesBothSSEEndsAndKeepsOtherAccountStreaming() async throws {
        let firstGuest = PublishedSocket()
        let secondGuest = PublishedSocket()
        let first = try fixture { socket, _, _, _ in
            try socket.write(Self.sseHead)
            firstGuest.set(socket)
        }
        let second = try fixture { socket, _, _, _ in
            try socket.write(Self.sseHead)
            secondGuest.set(socket)
        }
        defer { first.proxy.closeAll(); second.proxy.closeAll() }
        try await Task.detached {
            let a = try first.client()
            let b = try second.client()
            try first.write(a)
            try second.write(b)
            let guestA = try firstGuest.get()
            let guestB = try secondGuest.get()
            let aReader = PluginSocketReader(a)
            let bReader = PluginSocketReader(b)
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            _ = try aReader.httpLine(limit: 128, by: deadline)
            _ = try aReader.headers(budget: 1024, by: deadline)
            _ = try bReader.httpLine(limit: 128, by: deadline)
            _ = try bReader.headers(budget: 1024, by: deadline)

            let revokeDeadline = ContinuousClock.now.advanced(by: .seconds(1))
            _ = first.gate.advance()
            XCTAssertTrue(try a.receive(upTo: 1024, by: revokeDeadline).isEmpty)
            XCTAssertTrue(try guestA.receive(upTo: 1024, by: revokeDeadline).isEmpty)
            XCTAssertLessThan(ContinuousClock.now, revokeDeadline)

            try guestB.write(Data("data: hello-http\n\n".utf8))
            let chunkSize = try bReader.httpLine(limit: 128, by: deadline)
            let n = try PluginHTTP.chunkSize(chunkSize)
            XCTAssertEqual(try bReader.readExactly(n, by: deadline), Data("data: hello-http\n\n".utf8))
            let paused = try first.client()
            try first.write(paused)
            let response = try Self.readAll(paused)
            XCTAssertTrue(response.hasPrefix("http/1.1 503 "))
        }.value
    }

    func testListeningWithoutAGuestOrAfterRevocationIsNotForwarding() throws {
        let fixture = try fixture { _, _, _, _ in XCTFail("Unexpected request") }
        defer { fixture.proxy.closeAll() }
        XCTAssertTrue(fixture.proxy.forwarding(Self.id))
        fixture.proxy.setGuests([:])
        XCTAssertTrue(fixture.proxy.listening(Self.id))
        XCTAssertFalse(fixture.proxy.forwarding(Self.id))
        fixture.proxy.setGuests([Self.id: Self.route])
        XCTAssertTrue(fixture.proxy.forwarding(Self.id))
        fixture.gate.close()
        XCTAssertTrue(fixture.proxy.listening(Self.id))
        XCTAssertFalse(fixture.proxy.forwarding(Self.id))
    }

    func testInstanceChangeClosesIdleKeepAliveAndPortCannotBeTakenByAnotherAccount() async throws {
        let fixture = try fixture { socket, _, _, _ in
            try socket.write(Data("HTTP/1.1 204 No Content\r\n\r\n".utf8))
        }
        defer { fixture.proxy.closeAll() }
        XCTAssertThrowsError(try PluginSocket.bindLoopback(port: fixture.credential.hostPort))
        try await Task.detached {
            let client = try fixture.client()
            try fixture.write(client)
            let reader = PluginSocketReader(client)
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            let reply = try reader.httpLine(limit: 128, by: deadline)
            XCTAssertTrue(reply.starts(with: "HTTP/1.1 204 ".utf8))
            _ = try reader.headers(budget: 1024, by: deadline)

            let revokeDeadline = ContinuousClock.now.advanced(by: .seconds(1))
            fixture.proxy.setGuests(["hello-http": .init(bootID: String(repeating: "a", count: 32),
                                                         instanceID: String(repeating: "c", count: 32), generation: 1)])
            XCTAssertTrue(try client.receive(upTo: 1024, by: revokeDeadline).isEmpty)
        }.value
        fixture.proxy.closeAll()
        let reopened = try PluginSocket.bindLoopback(port: fixture.credential.hostPort)
        XCTAssertEqual(reopened.port, fixture.credential.hostPort)
        reopened.socket.close()
    }

    func testRevocationCancelsAnInFlightDialAndClosesItsLateSocket() async throws {
        let held = HeldDial()
        let fixture = try fixture(holdDial: held) { _, _, _, _ in XCTFail("Cancelled dial reached the guest") }
        defer { fixture.proxy.closeAll() }
        let client = try fixture.client()
        try fixture.write(client)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while held.complete == nil, .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let complete = try XCTUnwrap(held.complete)
        let revokeDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        fixture.gate.close()
        XCTAssertTrue(try client.receive(upTo: 1024, by: revokeDeadline).isEmpty)

        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail("socketpair failed") }
        let guest = try PluginSocket(fds[1])
        complete(.init(fds[0]))
        XCTAssertTrue(try guest.receive(upTo: 1024, by: revokeDeadline).isEmpty)
    }

    func testStablePortCannotShadowAnExistingWildcardSocket() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return XCTFail("socket failed") }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.bind(fd, $0, length) == 0, listen(fd, 1) == 0 else { return -1 }
                return Int(getsockname(fd, $0, &length))
            }
        }
        XCTAssertEqual(status, 0)
        XCTAssertNotEqual(address.sin_port, 0)
        XCTAssertThrowsError(try PluginSocket.bindLoopback(port: UInt16(bigEndian: address.sin_port))) {
            XCTAssertEqual($0 as? PluginControlError, .portInUse)
        }
    }

    @MainActor
    private final class HeldDial {
        var complete: ((PluginLoopbackProxy.ConnectedFD?) -> Void)?
    }

    private nonisolated static let sseHead = Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".utf8)

    private final class PublishedSocket: @unchecked Sendable {
        let lock = NSLock()
        let ready = DispatchSemaphore(value: 0)
        var socket: PluginSocket?

        func set(_ socket: PluginSocket) {
            lock.withLock { self.socket = socket }
            ready.signal()
        }

        func get() throws -> PluginSocket {
            guard ready.wait(timeout: .now() + 3) == .success, let socket = lock.withLock({ socket })
            else { throw PluginSocket.Failure.timeout }
            return socket
        }
    }

    func testThinkingNeverCountsAsAnAnswer() throws {
        let frames = PluginTestService.answer.components(separatedBy: "\n\n")
        let begin = frames[0] + "\n\n"
        let end = frames.dropFirst(4).joined(separator: "\n\n")
        let thinking = [
            #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"..."}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"example"}}"#
        ].map { "data: \($0)\n\n" }.joined()
        let close = frames[3] + "\n\n"
        let answer = frames.dropFirst().joined(separator: "\n\n").replacingOccurrences(of: #""index":0"#, with: #""index":1"#)
        try PluginConnectionTest.verifyAnswer(Data((begin + thinking + close + answer).utf8))
        let redacted = #"data: {"type":"content_block_start","index":0,"content_block":{"type":"redacted_thinking","data":"..."}}"#
        try PluginConnectionTest.verifyAnswer(Data((begin + redacted + "\n\n" + close + answer).utf8))
        XCTAssertThrowsError(try PluginConnectionTest.verifyAnswer(Data((begin + thinking + answer).utf8)))
        XCTAssertThrowsError(try PluginConnectionTest.verifyAnswer(Data((begin + thinking + close + end).utf8)))
    }

    func testOnlyCompleteToolUseWithMatchingStopIsAccepted() throws {
        let tool = PluginTestService.answer
            .replacingOccurrences(of: #"{"type":"text","text":""}"#,
                                  with: #"{"type":"tool_use","id":"call1","name":"connection_check","input":{}}"#)
            .replacingOccurrences(of: #""type":"text_delta","text":"1""#,
                                  with: #""type":"input_json_delta","partial_json":"{}""#)
            .replacingOccurrences(of: "end_turn", with: "tool_use")
        try PluginConnectionTest.verifyAnswer(Data(tool.utf8))
        for broken in [String(tool.dropLast(10)), tool.replacingOccurrences(of: "connection_check", with: "unknown"),
                       tool.replacingOccurrences(of: #""{}""#, with: #""{""#),
                       tool.replacingOccurrences(of: #""stop_reason":"tool_use""#, with: #""stop_reason":"end_turn""#)] {
            XCTAssertThrowsError(try PluginConnectionTest.verifyAnswer(Data(broken.utf8)))
        }
    }
}

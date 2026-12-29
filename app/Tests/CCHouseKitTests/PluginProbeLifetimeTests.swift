import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

@MainActor
final class PluginProbeLifetimeTests: XCTestCase {
    private let body = Data(PluginTestService.answer.utf8)

    /// Real TCP listener and HTTP forwarding. Only the guest transport is a socket pair.
    @MainActor private final class Service {
        let proxy: PluginLoopbackProxy
        let probe: PluginConnectionTest
        private var peers: [PluginSocket] = []

        init() throws {
            let proxy = PluginLoopbackProxy(connect: { $0(nil) })
            self.proxy = proxy
            let manifest = try PluginManifest.decode(Data(#"""
            {
              "schema":0,"id":"hello-http","name":"Hello HTTP","version":"0.1.0","arch":"linux-arm64",
              "entry":"bin/hello-http","health":{"path":"/healthz"},"capabilities":["http","sse"],
              "http":{"methods":["GET","POST"],"path_prefixes":["/v1/"],
                      "response_types":["application/json","text/event-stream"]}
            }
            """#.utf8))
            let bound = try PluginSocket.bindLoopback(port: 0)
            let credential = try PluginCredential(instance: UUID(), plugin: manifest.id, port: bound.port)
            bound.socket.close()
            XCTAssertTrue(proxy.updateListeners([manifest.id: .init(credential: credential, policy: manifest.http)]).isEmpty)
            proxy.setGuests([manifest.id: .init(bootID: String(repeating: "a", count: 32),
                                                instanceID: String(repeating: "b", count: 32), generation: 1)])
            proxy.setNetwork(1)
            let revision = try XCTUnwrap(proxy.revision(for: credential))
            probe = PluginConnectionTest(credential: credential, proxy: proxy, revision: revision)
            proxy.connectForTests = { [weak self] complete in
                var pair: [Int32] = [-1, -1]
                guard let self, socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { complete(nil); return }
                do { peers.append(try PluginSocket(pair[1])) }
                catch { close(pair[0]); complete(nil); return }
                complete(.init(pair[0]))
            }
        }

        func start(timeout: Duration = .seconds(5)) -> Task<Data, Error> {
            Task { try await probe.request(model: "claude-sonnet-4-6", deadline: .now + timeout) }
        }

        func next(sendHead: Bool = true) async throws -> PluginSocket {
            let by = ContinuousClock.now + .seconds(3)
            while peers.isEmpty && .now < by { try await Task.sleep(for: .milliseconds(2)) }
            let guest = try XCTUnwrap(peers.first)
            peers.removeFirst()
            let reader = PluginSocketReader(guest)
            _ = try reader.line(limit: 1024, by: by)
            try guest.write(Data("{\"ok\":true}\n".utf8))
            _ = try reader.httpLine(limit: 1024, by: by)
            let headers = try reader.headers(budget: 2048, by: by)
            if case .length(let n) = try PluginHTTP.Framing(headers) { _ = try reader.readExactly(n, by: by) }
            if sendHead {
                let n = PluginTestService.answer.utf8.count
                try guest.write(Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(n)\r\n\r\n".utf8))
            }
            return guest
        }

        func stream(halfClose: Bool = false, expected: Int = 200) async throws -> (PluginSocketReader, PluginSocket) {
            let credential = probe.credential
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_port = credential.hostPort.bigEndian
            address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard result == 0 else { close(fd); throw PluginSocket.Failure.io }
            let client = try PluginSocket(fd)
            try client.write(Data(("GET /v1/models HTTP/1.1\r\nHost: localhost:\(credential.hostPort)\r\n" +
                "Authorization: Bearer \(credential.token)\r\nConnection: close\r\n\r\n").utf8))
            if halfClose { XCTAssertEqual(shutdown(fd, SHUT_WR), 0) }
            let guest = try await next()
            let reader = PluginSocketReader(client)
            let by = ContinuousClock.now + .seconds(2)
            let status = try reader.httpLine(limit: 128, by: by)
            XCTAssertTrue(status.starts(with: "HTTP/1.1 \(expected) ".utf8), String(decoding: status, as: UTF8.self))
            _ = try reader.headers(budget: 2048, by: by)
            return (reader, guest)
        }
    }

    func testTimeoutReturnsLastSlotBeforeLateBodyAndPreservesHalfClose() async throws {
        let service = try Service()
        defer { service.proxy.closeAll() }
        var streams = [try await service.stream(halfClose: true)]
        let task = service.start(timeout: .seconds(1))
        let silent = try await service.next()
        do { _ = try await task.value; XCTFail("Silent response succeeded") }
        catch PluginConnectionTest.Failure.timeout {}
        XCTAssertTrue(try silent.receive(upTo: 1, by: .now + .milliseconds(500)).isEmpty)
        for _ in 1..<8 { streams.append(try await service.stream()) }
        _ = try await service.stream(expected: 429)
        try? silent.write(body)
        for (reader, guest) in streams {
            try guest.write(body)
            XCTAssertEqual(try reader.readExactly(body.count, by: .now + .seconds(2)), body)
        }
    }

    func testRepeatedCancellationOnlyEndsTheSelectedProbe() async throws {
        let service = try Service()
        defer { service.proxy.closeAll() }
        let survivor = service.start(timeout: .seconds(15))
        let original = try await service.next()
        for index in 0..<10 {
            let task = service.start()
            let silent = try await service.next(sendHead: index != 0)
            if index == 1 { try silent.write(body.prefix(1)) }
            try await Task.sleep(for: .milliseconds(20))
            task.cancel()
            do { _ = try await task.value; XCTFail("Cancelled response succeeded") }
            catch is CancellationError {}
            XCTAssertTrue(try silent.receive(upTo: 1, by: .now + .milliseconds(500)).isEmpty)
            XCTAssertTrue(service.proxy.hasAdmittedClients)
        }
        try original.write(body)
        let received = try await survivor.value
        try PluginConnectionTest.verifyAnswer(received)
        XCTAssertEqual(received, body)
        let by = ContinuousClock.now + .seconds(1)
        while service.proxy.hasAdmittedClients && .now < by { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(service.proxy.hasAdmittedClients)
    }
}

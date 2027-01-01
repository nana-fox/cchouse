import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

/// Exercises real listener, authentication, HTTP framing, and guest admission without a VM.
final class PluginTestService: @unchecked Sendable {
    static let models = #"{"data":[{"id":"other"},{"id":"claude-sonnet-4-6"}]}"#
    static let answer = [
        #"{"type":"message_start","message":{"type":"message","role":"assistant","content":[]}}"#,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"1"}}"#,
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#,
        #"{"type":"message_stop"}"#
    ].map { "data: \($0)\n\n" }.joined()

    struct Reply {
        var models = PluginTestService.models
        var expectedProbeModel = "claude-sonnet-4-6"
        var listCode = 200
        var answer = PluginTestService.answer
        var code = 200
        var delay: TimeInterval = 0
        var rejectTools = false
    }

    private let lock = NSLock()
    private var response = Reply()
    private var messages = 0
    private var lists = 0
    var counts: (Int, Int) { lock.withLock { (lists, messages) } }
    func respond(_ reply: Reply) { lock.withLock { response = reply; lists = 0; messages = 0 } }

    /// Existing restore/update tests start with an already configured, powered-off account.
    @MainActor
    static func seedActivation(_ manager: PluginManager, model: AppModel, id: String,
                               selection: PluginAccountSelection) async throws -> PluginHostActivation.Activation {
        let enabled = try await manager.enable(id, selection: selection)
        let paths = model.store.paths
        let credential = try XCTUnwrap(PluginSecrets(paths: paths).load(enabled.account, plugin: id))
        let ref = PluginHostActivation.Reference(account: enabled.account, accountInstanceUUID: credential.accountInstanceUUID,
                                                 pluginID: id, tokenVersion: credential.tokenVersion)
        return try model.store.hostActivation.use(ref, endpoint: .init(port: credential.hostPort, token: credential.token),
                                                  lookup: { HostPluginActivation.endpoint(for: $0, in: paths) })
    }

    static func command(_ request: ControlRequest, socket path: String) async throws -> ControlResponse.Parsed {
        try await Task.detached {
            var address = try XCTUnwrap(ControlServer.address(path))
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw RuntimeError("fixture socket failed") }
            defer { close(fd) }
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { throw RuntimeError("fixture connect failed") }
            let requestLine = request.line()
            guard requestLine.withUnsafeBytes({ write(fd, $0.baseAddress!, $0.count) }) == requestLine.count else {
                throw RuntimeError("fixture write failed")
            }
            var reply = Data(), byte: UInt8 = 0
            while read(fd, &byte, 1) == 1, byte != 10 { reply.append(byte) }
            return try XCTUnwrap(ControlResponse.parse(reply))
        }.value
    }

    private var control: PluginSocket?
    private var writer: Int32 = -1

    @MainActor
    func stop(_ rt: AccountRuntime) {
        rt.guest.close()
        rt.vmState = .stopped
        rt.netGate.close()
        control?.close()
        if writer >= 0 { close(writer); writer = -1 }
    }

    @MainActor
    func connectBeforePing(_ rt: AccountRuntime) throws {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw PluginSocket.Failure.io }
        let peer = try PluginSocket(pair[1])
        if writer >= 0 {
            rt.guest.dropConnection()
            control?.close()
            close(writer)
        }
        control = peer
        writer = pair[0]
        rt.guest.adopt(writer: SerialFDWriter(fd: writer, generation: rt.guest.connectionGeneration + 1))
    }

    @MainActor
    func start(_ rt: AccountRuntime, entry: PluginLibrary.Entry, trial: Bool = false) async throws {
        try connectBeforePing(rt)
        let peer = try XCTUnwrap(control)
        rt.pluginShareRoot = try PluginArtifactStore.prepareShare(in: rt.paths)
        rt.readyVM = UUID()
        rt.bootedMode = .fixedNode
        rt.vmState = .running
        rt.setNetConnectedForTesting(true)
        rt.plugins.networkChanged(generation: rt.netGate.open())
        let boot = String(repeating: "a", count: 32)
        rt.plugins.receivePing(["guestd_boot_id": .string(boot), "plugin_sync_generation": .unsigned(0),
                                "plugin_sweep_state": .string("clean"), "capabilities": .array(trial ? [.string("plugin_host"), .string("plugin_trial_v1")] : [.string("plugin_host")])])
        let line = try await Task.detached {
            try PluginSocketReader(peer).line(limit: 4096, by: .now + .seconds(3))
        }.value
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
        rt.guest.handle(try JSONSerialization.data(withJSONObject: [
            "id": try XCTUnwrap(request["id"]), "ok": true, "guestd_boot_id": boot,
            "sync_generation": try XCTUnwrap(request["sync_generation"]), "forward_ready": true,
            "plugin_sweep_state": "clean", "results": [["id": entry.id, "state": "running",
                                                       "instance_id": String(repeating: "b", count: 32)]]
        ]))
        let deadline = ContinuousClock.now + .seconds(2)
        while !rt.plugins.proxy.forwarding(entry.id) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(rt.plugins.proxy.forwarding(entry.id))
        rt.plugins.proxy.connectForTests = { [self] complete in
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { complete(nil); return }
            let guest = try? PluginSocket(pair[1])
            complete(.init(pair[0]))
            guard let guest else { return }
            Thread.detachNewThread { [self] in try? serve(guest) }
        }
    }

    @MainActor
    func nextSync() async throws -> [String: Any] {
        let socket = try XCTUnwrap(control)
        let line = try await Task.detached {
            try PluginSocketReader(socket).line(limit: 4096, by: .now + .seconds(5))
        }.value
        return try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
    }

    @MainActor
    func acknowledge(_ request: [String: Any], in rt: AccountRuntime, id: String, running: Bool) throws {
        var status = ["id": id, "state": running ? "running" : "stopped"]
        if running { status["instance_id"] = String(repeating: "c", count: 32) }
        rt.guest.handle(try JSONSerialization.data(withJSONObject: [
            "id": try XCTUnwrap(request["id"]), "ok": true, "guestd_boot_id": try XCTUnwrap(request["guestd_boot_id"]),
            "sync_generation": try XCTUnwrap(request["sync_generation"]), "forward_ready": true,
            "plugin_sweep_state": "clean", "results": [status]
        ]))
    }

    private func serve(_ socket: PluginSocket) throws {
        let deadline = ContinuousClock.now + .seconds(3)
        let reader = PluginSocketReader(socket)
        _ = try reader.line(limit: 1024, by: deadline)
        try socket.write(Data("{\"ok\":true}\n".utf8))
        let line = String(decoding: try reader.httpLine(limit: 1024, by: deadline), as: UTF8.self)
        let headers = try reader.headers(budget: 2048, by: deadline)
        XCTAssertFalse(headers.contains { $0.name == "authorization" })
        let listing = line == "GET /v1/models HTTP/1.1"
        var hasTools = false
        if !listing {
            XCTAssertEqual(line, "POST /v1/messages HTTP/1.1")
            guard case .length(let n) = try PluginHTTP.Framing(headers) else { return XCTFail() }
            let body = try reader.readExactly(n, by: deadline)
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(request["model"] as? String, lock.withLock { response.expectedProbeModel })
            XCTAssertEqual(request["stream"] as? Bool, true)
            let tools = request["tools"] as? [[String: Any]]
            hasTools = tools?.isEmpty == false
            XCTAssertEqual(tools?.count, 1)
            XCTAssertEqual(tools?.first?["name"] as? String, "connection_check")
            XCTAssertEqual((tools?.first?["input_schema"] as? [String: Any])?["type"] as? String, "object")
            XCTAssertEqual((request["messages"] as? [[String: String]])?.first?["content"], "只回复 OK")
        }
        let reply = lock.withLock {
            if listing { lists += 1 } else { messages += 1 }
            return response
        }
        if !listing { Thread.sleep(forTimeInterval: reply.delay) }
        let code = listing ? reply.listCode : (reply.rejectTools && hasTools ? 400 : reply.code)
        let type = listing || code != 200 ? "application/json" : "text/event-stream"
        let data = listing ? reply.models : reply.answer
        try socket.write(Data("HTTP/1.1 \(code) Response\r\nContent-Type: \(type)\r\nContent-Length: \(data.utf8.count)\r\n\r\n\(data)".utf8))
    }
}

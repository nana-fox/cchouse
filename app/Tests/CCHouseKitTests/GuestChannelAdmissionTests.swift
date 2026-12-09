import AppKit
import CCHCore
import Darwin
import XCTest
@testable import CCHouseKit

@MainActor
final class GuestChannelAdmissionTests: XCTestCase {

    func testPluginStopProofContinuesFromPingGenerationAndWaitsForCleanSweep() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-plugin-control-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID("hello-http"))
        var config = AccountConfig(id: id, displayName: "Hello HTTP", macAddress: "02:11:22:33:44:55", cpus: 2,
                                   memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: false)
        config = try store.save(config)
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail("socketpair failed") }
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        let guest = GuestChannel(writer: writer)
        defer { guest.close(); close(fds[0]) }
        let peer = try PluginSocket(fds[1])
        let rt = AccountRuntime(config: config, store: store, guest: guest)
        let vm = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        let boot = String(repeating: "a", count: 32)
        rt.confirmGuestPing(for: vm, body: ["guestd_boot_id": .string(boot), "plugin_sync_generation": .unsigned(0),
                                          "plugin_sweep_state": .string("sweeping")])
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        defer { rt.finishOperation(permit); peer.close() }
        let service = Task.detached {
            let reader = PluginSocketReader(peer)
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            for step in 0..<4 {
                let bytes = try reader.line(limit: 4096, by: deadline)
                let request = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                let requestID = try XCTUnwrap(request["id"] as? String)
                let reply: [String: Any]
                if step == 1 {
                    XCTAssertEqual(request["op"] as? String, "ping")
                    reply = ["id": requestID, "ok": true, "guestd_boot_id": boot, "plugin_sync_generation": 20,
                             "plugin_sweep_state": "sweeping"]
                } else {
                    let generation = step == 0 ? 1 : 19 + step
                    XCTAssertEqual(request["op"] as? String, "plugin_sync")
                    XCTAssertEqual(request["sync_generation"] as? Int, generation)
                    XCTAssertEqual(request["plugins"] as? [String], [])
                    XCTAssertNil(request["stop_ids"])
                    if step == 0 {
                        reply = ["id": requestID, "ok": false, "error": "superseded", "code": "stale_generation"]
                    } else {
                        reply = ["id": requestID, "ok": true, "guestd_boot_id": boot, "sync_generation": generation,
                                 "plugin_sweep_state": step == 2 ? "sweeping" : "clean", "forward_ready": true,
                                 "results": [["id": "hello-http", "state": "stopped"]]]
                    }
                }
                let replyLine = try JSONSerialization.data(withJSONObject: reply)
                await guest.handle(replyLine)
            }
        }
        try await rt.plugins.proveStopped(nil, owner: permit, timeout: .seconds(4))
        try await service.value
        XCTAssertEqual(rt.operation, permit)
    }


    func testQuitDropsQueuedInteractionWithoutCuttingStartedFrame() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-guest-admission-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID("input"))
        let config = AccountConfig(id: id, displayName: "Input", macAddress: "02:11:22:33:44:55", cpus: 2,
                                   memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        try store.save(config)
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail("socketpair failed") }
        defer { close(fds[0]); close(fds[1]) }
        var bufferSize: Int32 = 4096
        XCTAssertEqual(setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size)), 0)
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        defer { writer.cancelAndDrain() }
        let guest = GuestChannel(writer: writer)
        let rt = AccountRuntime(config: config, store: store, guest: guest)
        let started = GuestProtocol.Request.clipboardSet(String(repeating: "a", count: 512 * 1024))
        guest.send(started)
        var ready = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 2000) == 1 else { return XCTFail("First frame did not start") }
        guest.send(.pasteText("queued ordinary input"))
        rt.closeAdmission()
        guest.send(.pasteText("new ordinary input")) { result in
            if case .success = result { XCTFail("Quit admitted a new interaction") }
        }
        guest.send(.ping)

        let first = try started.line(id: "1")
        let last = try GuestProtocol.Request.ping.line(id: "3")
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while !received.suffix(last.count).elementsEqual(last) {
            guard poll(&ready, 1, 2000) == 1 else { return XCTFail("Guest channel did not finish writing") }
            let count = read(fds[1], &buffer, buffer.count)
            guard count > 0 else { return XCTFail("Guest channel closed before the last frame") }
            received.append(buffer, count: count)
        }
        XCTAssertTrue(received == first + last, "The started frame and system traffic are complete, with queued input dropped")
    }
}

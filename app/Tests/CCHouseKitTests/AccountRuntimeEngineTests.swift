import AppKit
import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

/// #496: generation binding of guest status replies and the typed gateway flush-failure state.
@MainActor
final class AccountRuntimeEngineTests: XCTestCase {
    private var root: URL!
    private var openFDs: [Int32] = []

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-eng-\(UUID().uuidString.prefix(8))")
    }

    override func tearDown() async throws {
        for fd in openFDs where fd >= 0 { close(fd) }
        openFDs.removeAll()
        try? FileManager.default.removeItem(at: root)
    }

    private func fixtureConfig(_ mode: NetworkMode) throws -> AccountConfig {
        let id = try XCTUnwrap(AccountID("engine"))
        let proxy: AccountConfig.Proxy? = mode == .fixedNode
            ? .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                    keychainRef: AccountConfig.keychainRef(for: id))
            : nil
        return AccountConfig(id: id, displayName: "engine", macAddress: "02:11:22:33:44:56",
                             cpus: 2, memoryMiB: 2048, network: mode, proxy: proxy, machineIdB64: "AAAA")
    }

    /// A runtime whose guest channel writes into a socketpair; `peerFD` reads what it sent.
    private func makeConnectedRuntime() throws -> (AccountRuntime, Int32) {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        openFDs.append(contentsOf: fds)
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        addTeardownBlock { writer.cancelAndDrain() }
        let store = AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        try store.prepareDirectories()
        let config = try fixtureConfig(.offline)
        try FileManager.default.createDirectory(at: store.paths.accountDir(config.id), withIntermediateDirectories: true)
        let saved = try store.save(config)
        let rt = AccountRuntime(config: saved, store: store, guest: GuestChannel(writer: writer))
        return (rt, fds[1])
    }

    @discardableResult
    private func bootVM(_ rt: AccountRuntime) -> UUID {
        let instance = rt.beginStartAttempt(mode: rt.mode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        return instance
    }

    /// Ids of the `claude_status` requests the guest channel has written so far.
    private func sentClaudeStatusIDs(_ rt: AccountRuntime, peerFD: Int32) throws -> [String] {
        let sentinel = try XCTUnwrap(rt.guest.send(.ping))
        var buffer = Data()
        var scratch = [UInt8](repeating: 0, count: 4096)
        var ids: [String] = []
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let op = object["op"] as? String, let id = object["id"] as? String else { continue }
                if op == "ping", id == sentinel { return ids }
                if op == "claude_status" { ids.append(id) }
            }
            var ready = pollfd(fd: peerFD, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 100) == 1 else { continue }
            let n = read(peerFD, &scratch, scratch.count)
            guard n > 0 else { break }
            buffer.append(contentsOf: scratch.prefix(n))
        }
        XCTFail("guest channel never flushed the sentinel ping")
        return ids
    }

    // MARK: refreshClaudeStatus is bound to the VM that sent it

    func testClaudeStatusReplyFromReplacedVMIsDiscarded() throws {
        let (rt, peer) = try makeConnectedRuntime()
        bootVM(rt)
        rt.refreshClaudeStatus()
        let stale = try XCTUnwrap(try sentClaudeStatusIDs(rt, peerFD: peer).first)

        // The VM is replaced while the request is still in flight.
        bootVM(rt)
        XCTAssertNil(rt.claude)
        rt.guest.handle(Data(#"{"id":"\#(stale)","ok":true,"logged_in":true,"email":"old@example.invalid"}"#.utf8))

        XCTAssertNil(rt.claude, "a claude_status reply for an earlier VM must not publish into the current one")
        rt.teardown(error: nil)
    }

    func testClaudeStatusFailuresFromReplacedVMDoNotRaiseCurrentError() throws {
        let (rt, peer) = try makeConnectedRuntime()
        bootVM(rt)
        for _ in 0..<4 { rt.refreshClaudeStatus() }
        let stale = try sentClaudeStatusIDs(rt, peerFD: peer)
        XCTAssertEqual(stale.count, 4)

        bootVM(rt)
        for id in stale {
            rt.guest.handle(Data(#"{"id":"\#(id)","ok":false,"error":"guestd busy"}"#.utf8))
        }

        XCTAssertNil(rt.claudeStatusError, "retries of an earlier VM must not count against the current one")
        rt.teardown(error: nil)
    }

    func testClaudeStatusReplyForCurrentVMIsApplied() throws {
        let (rt, peer) = try makeConnectedRuntime()
        bootVM(rt)
        rt.refreshClaudeStatus()
        let id = try XCTUnwrap(try sentClaudeStatusIDs(rt, peerFD: peer).first)
        rt.guest.handle(Data(#"{"id":"\#(id)","ok":true,"logged_in":true,"email":"now@example.invalid"}"#.utf8))

        XCTAssertNotNil(rt.claude)
        XCTAssertNil(rt.claudeStatusError)
        rt.teardown(error: nil)
    }

    // MARK: gateway flush failure is typed, not matched on its copy

    private func makeModel(_ account: AccountConfig) throws -> AppModel {
        _ = NSApplication.shared
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        try store.save(account)
        return try AppModel(paths: paths, secrets: MemorySecretStore())
    }

    func testRestartHintFollowsTypedFlushFailureNotItsErrorCopy() throws {
        let model = try makeModel(try fixtureConfig(.fixedNode))
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)

        // The same words without a failed reset flush do not ask for a restart.
        rt.networkError = AccountRuntime.gatewayFlushFailure
        XCTAssertFalse(rt.gatewayFlushFailed)
        XCTAssertFalse(model.gatewayRestartRequired.contains(rt.id))

        rt.recordGatewayFlushFailure(for: attempt)
        XCTAssertTrue(rt.gatewayFlushFailed)
        XCTAssertEqual(rt.networkError, AccountRuntime.gatewayFlushFailure)
        XCTAssertTrue(model.gatewayRestartRequired.contains(rt.id))

        // A later, unrelated error does not clear it; only the end of that VM does.
        rt.lastError = "无法保存剪贴板设置"
        XCTAssertTrue(model.gatewayRestartRequired.contains(rt.id))
        rt.teardown(error: nil)
        XCTAssertFalse(rt.gatewayFlushFailed)
        XCTAssertFalse(model.gatewayRestartRequired.contains(rt.id))
    }
}

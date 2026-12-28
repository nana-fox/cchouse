import AppKit
import CCHCore
import Darwin
import Foundation
import SwiftUI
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
    private func makeConnectedRuntime(_ mode: NetworkMode = .hostDirect) throws -> (AccountRuntime, Int32) {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        openFDs.append(contentsOf: fds)
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        addTeardownBlock { writer.cancelAndDrain() }
        let store = AccountStore(paths: CCHPaths(root: root.appendingPathComponent(UUID().uuidString)), secrets: MemorySecretStore())
        try store.prepareDirectories()
        let config = try fixtureConfig(mode)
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
    private func sentClaudeStatusIDs(_ rt: AccountRuntime, peerFD: Int32, onPing: (String) -> Void = { _ in }) throws -> [String] {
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
                if op == "ping" { onPing(id) }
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

    private func makeDetailWindow() -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 760, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        return window
    }

    private func nextLoginRequest(_ rt: AccountRuntime, _ peer: Int32) async throws -> String {
        for _ in 0..<100 {
            if case .loading = rt.claudeQuery { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let ids = try sentClaudeStatusIDs(rt, peerFD: peer)
        XCTAssertEqual(ids.count, 1)
        return try XCTUnwrap(ids.first)
    }

    func testDetailRefreshRejectsOldNetworkReplyAndRunsOneFollowUp() throws {
        let (rt, peer) = try makeConnectedRuntime(.fixedNode)
        defer { rt.teardown(error: nil) }
        let vm = bootVM(rt)
        let row = ServiceLoginStatus(rt: rt, ready: true)
        // The overview must still receive its first answer if ping beats the gateway.
        rt.confirmGuestPing(for: vm, body: capability)
        reply(rt, try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first), email: "initial@example.invalid")
        XCTAssertEqual(rt.claude?.login, true)
        XCTAssertNil(row.session)
        rt.netConnected = true
        rt.refreshClaudeStatus()
        for _ in 0..<32 {
            let pending = try sentClaudeStatusIDs(rt, peerFD: peer)
            XCTAssertEqual(pending.count, 1)
            rt.netConnected = false
            XCTAssertNil(row.session)
            _ = rt.netGate.advance()
            rt.netConnected = true
            let visit = ServiceLoginStatus.Visit(session: try XCTUnwrap(row.session))
            for _ in 0..<10 { rt.refreshClaudeStatus() }
            XCTAssertTrue(try sentClaudeStatusIDs(rt, peerFD: peer).isEmpty)
            reply(rt, try XCTUnwrap(pending.first), email: "stale@example.invalid")
            XCTAssertNil(visit.login(rt.claude, in: row.session))
        }
        reply(rt, try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first), email: "current@example.invalid")
        XCTAssertEqual(rt.claude?.email, "current@example.invalid")
        XCTAssertTrue(try sentClaudeStatusIDs(rt, peerFD: peer).isEmpty)
    }

    func testDetailRefreshFromWorkspaceAndForeground() async throws {
        _ = NSApplication.shared
        let (rt, peer) = try makeConnectedRuntime()
        defer { rt.teardown(error: nil) }
        rt.confirmGuestPing(for: bootVM(rt), body: capability)
        reply(rt, try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first), email: "before@example.invalid")
        let paths = CCHPaths(root: root.appendingPathComponent("ui"))
        let model = try AppModel(paths: paths, secrets: MemorySecretStore(),
                                 hostActivation: PluginHostActivation(paths: paths, home: root))
        defer { model.shutdownControl() }
        model.serviceID = "magpie"
        let window = makeDetailWindow()
        defer { window.close() }
        window.contentView = NSHostingView(rootView: WorkspaceView(rt: rt).environmentObject(model))
        window.orderBack(nil)
        for foreground in [false, true] {
            if foreground { NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp) }
            let id = try await nextLoginRequest(rt, peer)
            reply(rt, id, email: "after@example.invalid")
            XCTAssertEqual(rt.claude?.email, "after@example.invalid")
        }
    }

    func testDetailRefreshStopsWhenRemovedAndDoesNotCrossAccounts() async throws {
        _ = NSApplication.shared
        let (first, a) = try makeConnectedRuntime()
        let (second, b) = try makeConnectedRuntime()
        defer { first.teardown(error: nil); second.teardown(error: nil) }
        for (rt, peer) in [(first, a), (second, b)] {
            rt.confirmGuestPing(for: bootVM(rt), body: capability)
            reply(rt, try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first), email: "initial@example.invalid")
        }
        let window = makeDetailWindow()
        defer { window.close() }
        let hidden = makeDetailWindow()
        defer { hidden.close() }
        func row(_ rt: AccountRuntime, covered: Bool = false) -> AnyView {
            AnyView(ServiceLoginStatus(rt: rt, ready: false, window: { covered ? hidden : nil },
                                       interval: .milliseconds(250)))
        }
        let host = NSHostingView(rootView: row(first))
        window.contentView = host
        window.orderBack(nil)
        let stale = try await nextLoginRequest(first, a)
        host.rootView = row(second)
        let current = try await nextLoginRequest(second, b)
        reply(second, current, email: "second@example.invalid")
        reply(first, stale, email: "first@example.invalid")
        XCTAssertEqual(second.claude?.email, "second@example.invalid")
        let poll = try await nextLoginRequest(second, b)
        second.guest.handle(Data(#"{"id":"\#(poll)","ok":true,"claude_status_version":2,"source":"claude_auth_status","auth_state":"logged_out","logged_in":false,"browser_logged_in":true}"#.utf8))
        XCTAssertEqual(second.claude?.login, false)
        XCTAssertNil(second.claude?.email)
        XCTAssertTrue(try sentClaudeStatusIDs(first, peerFD: a).isEmpty)
        host.rootView = row(first, covered: true)
        let returning = try await nextLoginRequest(first, a)
        reply(first, returning, email: "changed@example.invalid")
        XCTAssertEqual(first.claude?.email, "changed@example.invalid")
        XCTAssertEqual(second.claude?.login, false)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertTrue(try sentClaudeStatusIDs(first, peerFD: a).isEmpty)
        host.rootView = row(second)
        reply(second, try await nextLoginRequest(second, b), email: "second@example.invalid")
        host.rootView = AnyView(EmptyView())
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertTrue(try sentClaudeStatusIDs(first, peerFD: a).isEmpty)
        XCTAssertTrue(try sentClaudeStatusIDs(second, peerFD: b).isEmpty)
    }

    func testDetailRefreshOnServiceReadyAndNetworkRecovery() async throws {
        _ = NSApplication.shared
        let (rt, peer) = try makeConnectedRuntime(.fixedNode)
        defer { rt.teardown(error: nil) }
        rt.confirmGuestPing(for: bootVM(rt), body: capability)
        reply(rt, try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first), email: "initial@example.invalid")
        let window = makeDetailWindow()
        defer { window.close() }
        let host = NSHostingView(rootView: ServiceLoginStatus(rt: rt, ready: false))
        window.contentView = host
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(try sentClaudeStatusIDs(rt, peerFD: peer).isEmpty)
        for trigger in 0...1 {
            if trigger == 0 { rt.netConnected = true }
            else { host.rootView = ServiceLoginStatus(rt: rt, ready: true) }
            let pending = try await nextLoginRequest(rt, peer)
            reply(rt, pending, email: "new@example.invalid")
        }
    }

    func testDetailRefreshTimeoutHidesIdentityAndLateReply() async throws {
        let (rt, peer) = try makeConnectedRuntime()
        defer { rt.teardown(error: nil) }
        rt.confirmGuestPing(for: bootVM(rt), body: capability)
        reply(rt, try await nextLoginRequest(rt, peer), email: "old@example.invalid")
        let row = ServiceLoginStatus(rt: rt, ready: true)
        let visit = ServiceLoginStatus.Visit(session: try XCTUnwrap(row.session))
        rt.refreshClaudeStatus()
        let pending = try await nextLoginRequest(rt, peer)
        let deadline = ContinuousClock.now + .seconds(12)
        while rt.claudeStatusError == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(rt.claudeStatusError)
        reply(rt, pending, email: "late@example.invalid")
        XCTAssertNil(rt.claude)
        XCTAssertNil(visit.login(rt.claude, in: row.session))
    }

    func testClaudeStatusReplyFromReplacedVMIsDiscarded() throws {
        let (rt, peer) = try makeConnectedRuntime()
        rt.confirmGuestPing(for: bootVM(rt), body: capability)
        let stale = try XCTUnwrap(try sentClaudeStatusIDs(rt, peerFD: peer).first)

        // The VM is replaced while the request is still in flight.
        bootVM(rt)
        XCTAssertNil(rt.claude)
        rt.guest.handle(Data(#"{"id":"\#(stale)","ok":true,"claude_status_version":2,"source":"claude_auth_status","auth_state":"logged_in","logged_in":true,"email":"old@example.invalid"}"#.utf8))

        XCTAssertNil(rt.claude, "a claude_status reply for an earlier VM must not publish into the current one")
        rt.teardown(error: nil)
    }

    func testClaudeStatusFailuresFromReplacedVMDoNotRaiseCurrentError() throws {
        let (rt, peer) = try makeConnectedRuntime()
        rt.confirmGuestPing(for: bootVM(rt), body: capability)
        for _ in 0..<4 { rt.refreshClaudeStatus() }
        let stale = try sentClaudeStatusIDs(rt, peerFD: peer)
        XCTAssertEqual(stale.count, 1)

        bootVM(rt)
        for id in stale {
            rt.guest.handle(Data(#"{"id":"\#(id)","ok":false,"error":"guestd busy"}"#.utf8))
        }

        XCTAssertNil(rt.claudeStatusError, "retries of an earlier VM must not count against the current one")
        rt.teardown(error: nil)
    }

    func testClaudeStatusReplyForCurrentVMIsApplied() throws {
        let (rt, peer) = try makeConnectedRuntime()
        rt.confirmGuestPing(for: bootVM(rt), body: capability)
        let id = try XCTUnwrap(try sentClaudeStatusIDs(rt, peerFD: peer).first)
        rt.guest.handle(Data(#"{"id":"\#(id)","ok":true,"claude_status_version":2,"source":"claude_auth_status","auth_state":"logged_in","logged_in":true,"email":"now@example.invalid"}"#.utf8))

        XCTAssertEqual(rt.claude?.email, "now@example.invalid")
        XCTAssertNil(rt.claudeStatusError)
        rt.teardown(error: nil)
    }

    private let capability: GuestChannel.Body = ["claude_status_version": .unsigned(2)]

    private func reply(_ rt: AccountRuntime, _ id: String, email: String) {
        let reset = Int(Date().timeIntervalSince1970) + 1200
        rt.guest.handle(Data(#"{"id":"\#(id)","ok":true,"claude_status_version":2,"source":"claude_auth_status","auth_state":"logged_in","logged_in":true,"email":"\#(email)","usage_cache":{"five_hour":{"used_percentage":26,"resets_at":\#(reset)}}}"#.utf8))
    }

    func testClaudeStatusWaitsForPingAndDeclinesLegacyAndOffline() throws {
        for mode in [NetworkMode.hostDirect, .offline] {
            let (rt, peer) = try makeConnectedRuntime(mode)
            let instance = bootVM(rt)
            rt.refreshClaudeStatus()
            XCTAssertTrue(try sentClaudeStatusIDs(rt, peerFD: peer).isEmpty)
            rt.confirmGuestPing(for: instance, body: mode == .offline ? capability : [:])
            rt.refreshClaudeStatus()
            XCTAssertTrue(try sentClaudeStatusIDs(rt, peerFD: peer).isEmpty)
            XCTAssertNil(rt.claude)
            if mode != .offline { XCTAssertNotNil(rt.claudeStatusError) }
            rt.teardown(error: nil)
        }
    }

    func testClaudeStatusCoalescesAndSeparatesFirstLoginAndSwitch() throws {
        let (rt, peer) = try makeConnectedRuntime()
        rt.confirmGuestPing(for: bootVM(rt), body: capability)
        for _ in 0..<12 { rt.refreshClaudeStatus() }
        let ids = try sentClaudeStatusIDs(rt, peerFD: peer)
        XCTAssertEqual(ids.count, 1)
        let id = try XCTUnwrap(ids.first)
        rt.guest.handle(Data(#"{"id":"\#(id)","ok":true,"claude_status_version":2,"source":"claude_auth_status","auth_state":"logged_out","logged_in":false}"#.utf8))
        XCTAssertEqual(rt.claude?.login, false)
        let follow = try sentClaudeStatusIDs(rt, peerFD: peer)
        XCTAssertEqual(follow.count, 1)
        reply(rt, try XCTUnwrap(follow.first), email: "a@example.invalid")
        XCTAssertEqual(rt.claude?.usageCache.count, 1)
        XCTAssertTrue(try sentClaudeStatusIDs(rt, peerFD: peer).isEmpty)
        for _ in 0..<2 {
            rt.refreshClaudeStatus()
            reply(rt, try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first), email: "b@example.invalid")
            XCTAssertEqual(rt.claude?.email, "b@example.invalid")
            XCTAssertEqual(rt.claude?.usageCache.count, 0)
        }
        rt.teardown(error: nil)
    }

    func testClaudeStatusDisconnectBeforePendingAndStaleRetry() throws {
        let (rt, peer) = try makeConnectedRuntime()
        let instance = bootVM(rt)
        rt.claudeHandshakeDeadline(for: instance, epoch: UUID())
        XCTAssertNil(rt.claudeStatusError)
        rt.claudeHandshakeDeadline(for: instance, epoch: rt.pingEpoch)
        XCTAssertNotNil(rt.claudeStatusError)
        rt.confirmGuestPing(for: instance, body: capability)
        XCTAssertNil(rt.claudeStatusError)
        let first = try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first)
        rt.guest.handle(Data(#"{"id":"\#(first)","ok":false,"error":"busy"}"#.utf8))
        guard case .retry(let ticket) = rt.claudeQuery else { return XCTFail("missing retry") }
        let epoch = rt.pingEpoch
        rt.refreshClaudeStatus()
        let stale = try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first)
        var count: Int?
        let disconnected = rt.guest.onDisconnected
        rt.guest.onDisconnected = { [weak rt] in count = rt?.claudeRetry; disconnected?() }
        rt.guest.dropConnection()
        XCTAssertEqual(count, 1, "pending failure on a closed channel cannot consume a retry")
        XCTAssertEqual(rt.claudeRetry, 0)
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        openFDs.append(contentsOf: fds)
        let writer = SerialFDWriter(fd: fds[0], generation: 2)
        addTeardownBlock { writer.cancelAndDrain() }
        rt.guest.adopt(writer: writer)
        rt.guest.onConnected?()
        var ping: String?
        XCTAssertTrue(try sentClaudeStatusIDs(rt, peerFD: fds[1]) { ping = $0 }.isEmpty)
        let pingID = try XCTUnwrap(ping)
        rt.guest.handle(Data(#"{"id":"\#(pingID)","ok":true,"claude_status_version":2}"#.utf8))
        let current = try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: fds[1]).first)
        reply(rt, current, email: "current@example.invalid")
        reply(rt, stale, email: "old@example.invalid")
        rt.retryIfCurrent(instance: instance, epoch: epoch, ticket: ticket)
        XCTAssertEqual(rt.claude?.email, "current@example.invalid")
        XCTAssertEqual(rt.claudeRetry, 0)
        XCTAssertTrue(try sentClaudeStatusIDs(rt, peerFD: fds[1]).isEmpty)
        rt.guest.dropConnection()
        XCTAssertNil(rt.claude)
        XCTAssertNotNil(rt.usageBoundary)
        rt.teardown(error: nil)
    }

    func testNoStaleAccountAfterQueryFailureOrUnknown() throws {
        let (rt, peer) = try makeConnectedRuntime()
        rt.confirmGuestPing(for: bootVM(rt), body: capability)
        reply(rt, try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first), email: "old@example.invalid")
        XCTAssertEqual(rt.claude?.usageCache.count, 1)
        rt.refreshClaudeStatus()
        let failed = try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first)
        rt.guest.handle(Data(#"{"id":"\#(failed)","ok":false,"error":"busy"}"#.utf8))
        XCTAssertNil(rt.claude)
        XCTAssertNotNil(rt.claudeStatusError)
        rt.refreshClaudeStatus()
        let unknown = try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first)
        rt.guest.handle(Data(#"{"id":"\#(unknown)","ok":true,"source":"unavailable","auth_state":"unknown","logged_in":false,"claude_status_version":2}"#.utf8))
        XCTAssertNotNil(rt.claude)
        XCTAssertNil(rt.claude?.login)
        XCTAssertNil(rt.claudeStatusError)
        XCTAssertEqual(rt.claudeRetry, 2)
        guard case .retry(let ticket) = rt.claudeQuery else { return XCTFail("unknown should retry") }
        let instance = try XCTUnwrap(rt.readyVM)
        rt.retryIfCurrent(instance: instance, epoch: rt.pingEpoch, ticket: ticket)
        reply(rt, try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first), email: "new@example.invalid")
        XCTAssertEqual(rt.claude?.email, "new@example.invalid")
        XCTAssertEqual(rt.claude?.usageCache.count, 0)
        XCTAssertEqual(rt.claudeRetry, 0)
        rt.retryIfCurrent(instance: instance, epoch: rt.pingEpoch, ticket: ticket)
        XCTAssertTrue(try sentClaudeStatusIDs(rt, peerFD: peer).isEmpty)
        rt.teardown(error: nil)
    }

    func testUnknownIdentityRetriesAtMostEightAttemptsThenAllowsExplicitRefresh() throws {
        let (rt, peer) = try makeConnectedRuntime()
        defer { rt.teardown(error: nil) }
        let instance = bootVM(rt)
        rt.confirmGuestPing(for: instance, body: capability)
        for attempt in 1...8 {
            let ids = try sentClaudeStatusIDs(rt, peerFD: peer)
            XCTAssertEqual(ids.count, 1)
            let id = try XCTUnwrap(ids.first)
            rt.guest.handle(Data(#"{"id":"\#(id)","ok":true,"source":"unavailable","auth_state":"unknown","logged_in":false,"claude_status_version":2}"#.utf8))
            XCTAssertNil(rt.claude?.login)
            XCTAssertNil(rt.claudeStatusError)
            XCTAssertEqual(rt.claudeRetry, attempt)
            if attempt < 8 {
                guard case .retry(let ticket) = rt.claudeQuery else { return XCTFail("missing retry") }
                rt.retryIfCurrent(instance: instance, epoch: rt.pingEpoch, ticket: ticket)
            }
        }
        guard case .idle = rt.claudeQuery else { return XCTFail("retry budget exhausted") }
        XCTAssertTrue(try sentClaudeStatusIDs(rt, peerFD: peer).isEmpty)
        rt.refreshClaudeStatus()
        let logout = try XCTUnwrap(sentClaudeStatusIDs(rt, peerFD: peer).first)
        rt.guest.handle(Data(#"{"id":"\#(logout)","ok":true,"claude_status_version":2,"source":"claude_auth_status","auth_state":"logged_out","logged_in":false}"#.utf8))
        XCTAssertEqual(rt.claude?.login, false)
        XCTAssertEqual(rt.claudeRetry, 0)
        guard case .idle = rt.claudeQuery else { return XCTFail("explicit logout should not retry") }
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

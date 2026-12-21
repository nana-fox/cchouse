import AppKit
import CCHCore
import SwiftTerm
import XCTest
@testable import CCHouseKit

/// Issue #503: AppModel reaches the window and menu only through injected host hooks, and the four
/// non-credential coordinators keep the facade's behavior.
@MainActor
final class AppModelCoordinatorTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        root = URL(fileURLWithPath: "/tmp/cch-coord-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private final class HookLog {
        var menuUpdates = 0
        var windowReads = 0
        var showMainWindow = 0
    }

    private func config(_ id: String, network: NetworkMode = .hostDirect, ip: String? = nil) -> AccountConfig {
        let accountID = AccountID(id)!
        let proxy: AccountConfig.Proxy? = network == .fixedNode
            ? .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                    keychainRef: AccountConfig.keychainRef(for: accountID))
            : nil
        return AccountConfig(id: accountID, displayName: "环境 \(id)", macAddress: "02:11:22:33:44:55",
                             cpus: 2, memoryMiB: 2048, network: network, proxy: proxy,
                             lastProbe: ip.map { .init(ip: $0, location: "Tokyo, Japan", isp: "Example ISP",
                                                       latencyMs: 95, checkedAt: Date()) },
                             machineIdB64: "AAAA")
    }

    private func makeModel(_ configs: [AccountConfig]) throws -> AppModel {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        for config in configs {
            try FileManager.default.createDirectory(at: paths.accountDir(config.id), withIntermediateDirectories: true)
            try store.save(config)
        }
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        addTeardownBlock { model.shutdownControl() }
        return model
    }

    private func recordingHooks(_ log: HookLog, window: NSWindow? = nil) -> AppHostHooks {
        AppHostHooks(
            updateWorkspaceMenu: { log.menuUpdates += 1 },
            mainWindow: { log.windowReads += 1; return window },
            showMainWindow: { log.showMainWindow += 1 }
        )
    }

    private func makeOnline(_ rt: AccountRuntime) {
        let attempt = rt.beginStartAttempt(mode: rt.mode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        if rt.mode == .fixedNode { rt.setNetConnectedForTesting(true) }
    }

    // MARK: injected host hooks

    func testWorkspaceMenuRefreshGoesThroughInjectedHook() throws {
        let model = try makeModel([config("cc01"), config("cc02")])
        let log = HookLog()
        model.hostHooks = recordingHooks(log)
        XCTAssertEqual(log.menuUpdates, 0)
        let other = try XCTUnwrap(model.runtimes.first { $0.id != model.selectedID })
        model.selectedID = other.id
        XCTAssertGreaterThanOrEqual(log.menuUpdates, 1, "selection change reconciles tabs and refreshes the workspace menu")
    }

    func testGenericBrowserOpenDoesNotSelectAnotherAccountOrActivateTheHost() throws {
        let model = try makeModel([config("cc01"), config("cc02")])
        let log = HookLog()
        model.hostHooks = recordingHooks(log)
        let rt = try XCTUnwrap(model.runtime(AccountID("cc02")!))
        makeOnline(rt)
        let deliver = try XCTUnwrap(rt.onGuestEvent)

        let current = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        makeOnline(current)
        model.selectedID = current.id
        model.tab = .terminal
        rt.claude = ClaudeStatus(loggedIn: true)
        model.showGuestBrowser(for: rt)
        deliver(rt, .browserOpened)
        XCTAssertEqual(log.showMainWindow, 0)
        XCTAssertEqual(model.selectedID, current.id)
        XCTAssertEqual(model.tab, .terminal)
        XCTAssertTrue(rt.browserOpened)
        XCTAssertFalse(current.browserOpened)
        XCTAssertTrue(model.clipboardPaused.isEmpty)
        XCTAssertNil(model.toast)
        deliver(current, .browserOpened)
        model.viewOpenedBrowser(current)
        XCTAssertEqual(model.tab, .browser)
        XCTAssertTrue(current.browserOpened)
        model.returnToTerminal(from: current)
        XCTAssertFalse(current.browserOpened)
        XCTAssertTrue(rt.browserOpened)
        XCTAssertEqual(model.tab, .terminal)
        XCTAssertNil(model.toast)
    }

    func testTerminalLinkOnlyLatestAcceptedClickNavigates() throws {
        try withTerminal { model, rt, peer in
            let first = try peer.click()
            let second = try peer.click()
            try peer.reply(first)
            XCTAssertEqual(model.tab, .terminal)
            XCTAssertTrue(model.clipboardPaused.isEmpty)
            try peer.reply(second)
            XCTAssertEqual(model.tab, .browser)
            XCTAssertTrue(model.clipboardPaused.contains(rt.id))
            XCTAssertTrue(try peer.drain().isEmpty, "No retry or clipboard push")
        }
    }

    func testTerminalLinkRejectsObsoleteOrUnconfirmedReplies() throws {
        try withTerminal { model, rt, peer in
            let other = try XCTUnwrap(model.runtimes.first { $0 !== rt })
            let late = try peer.click()
            model.selectedID = other.id
            model.selectedID = rt.id
            model.tab = .terminal
            try peer.reply(late)
            XCTAssertEqual(model.tab, .terminal)

            let sheet = try peer.click()
            model.sheet = .preferences
            model.sheet = nil
            try peer.reply(sheet)
            XCTAssertEqual(model.tab, .terminal)

            let dialog = try peer.click()
            model.dialog = .error("示例")
            model.dialog = nil
            try peer.reply(dialog)
            XCTAssertEqual(model.tab, .terminal)

            let reselect = try peer.click()
            model.setTab(.terminal)
            try peer.reply(reselect)
            XCTAssertEqual(model.tab, .terminal)

            let key = try peer.click()
            model.hostHooks.isMainWindowKey = { false }
            try peer.reply(key)
            XCTAssertEqual(model.tab, .terminal)
            model.hostHooks.isMainWindowKey = { true }
            let interrupted = try peer.click()
            model.workspaceResignedKey()
            try peer.reply(interrupted)
            XCTAssertEqual(model.tab, .terminal)

            let retired = try peer.click()
            let previous = rt.terminal.view
            try peer.attachPTY()
            rt.terminal.requestOpenLink(source: previous, request: BrowserPeer.linkRequest)
            XCTAssertTrue(try peer.drain().isEmpty, "A retired view cannot open another link")
            try peer.reply(retired)
            XCTAssertEqual(model.tab, .terminal)
            let refused = try peer.click()
            try peer.reply(refused, ok: false)
            XCTAssertEqual(model.tab, .terminal)
            XCTAssertTrue(model.toast?.message.contains("未能确认") == true)
            XCTAssertTrue(model.clipboardPaused.isEmpty)
            XCTAssertTrue(try peer.drain().isEmpty)
        }
    }

    func testTerminalLinkTimeoutDoesNotRetryOrAcceptLateSuccess() throws {
        try withTerminal { model, rt, peer in
            model.clipboardOAuthCoordinator.openTerminalLink("https://example.invalid/page", from: rt, timeout: 0.02)
            let id = try peer.readClick()
            let deadline = Date().addingTimeInterval(2)
            while model.toast == nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            XCTAssertTrue(model.toast?.message.contains("未能确认") == true)
            try peer.reply(id)
            XCTAssertEqual(model.tab, .terminal)
            XCTAssertTrue(model.clipboardPaused.isEmpty)
            XCTAssertTrue(try peer.drain().isEmpty)
        }
    }

    func testOrdinaryPageNoticeNeverReopensAndExpiresOnDisconnect() throws {
        try withTerminal { model, rt, peer in
            let id = try peer.click()
            rt.guest.handle(Data(#"{"event":"oauth_url","url":"https://example.invalid/ordinary"}"#.utf8))
            XCTAssertTrue(rt.browserOpened)
            model.dismissBrowserOpened(rt)
            rt.guest.handle(Data(#"{"event":"browser_opened"}"#.utf8))
            XCTAssertTrue(rt.browserOpened)
            XCTAssertEqual(model.tab, .terminal)
            XCTAssertTrue(try peer.drain().isEmpty, "No second open, status probe or clipboard traffic")
            rt.guest.dropConnection()
            XCTAssertFalse(rt.browserOpened)
            rt.guest.adopt(writer: SerialFDWriter(fd: peer.fd, generation: 2))
            try peer.reply(id)
            XCTAssertEqual(model.tab, .terminal)
            XCTAssertTrue(model.clipboardPaused.isEmpty)
        }
    }

    /// The real control channel and PTY use independent socket pairs. No window or system clipboard is needed.
    private func withTerminal(_ body: (AppModel, AccountRuntime, BrowserPeer) throws -> Void) throws {
        let model = try makeModel([config("cc01"), config("cc02")])
        let rt = try XCTUnwrap(model.selected)
        makeOnline(rt)
        rt.wireGuestReady(for: try XCTUnwrap(rt.readyVM))
        model.tab = .terminal
        model.hostHooks.isAppActive = { true }
        model.hostHooks.isMainWindowKey = { true }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.clipboardOAuthCoordinator.hostPasteboard = { board }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(pair[0]); close(pair[1]) }
        let writer = SerialFDWriter(fd: pair[0], generation: 1)
        rt.guest.adopt(writer: writer)
        let peer = BrowserPeer(model: model, runtime: rt, writer: writer, fd: pair[0], peer: pair[1])
        defer { rt.terminal.close(); rt.guest.close() }
        try peer.attachPTY()
        try body(model, rt, peer)
    }

    @MainActor
    private struct BrowserPeer {
        let model: AppModel
        let runtime: AccountRuntime
        let writer: SerialFDWriter
        let fd: Int32
        let peer: Int32

        func attachPTY() throws {
            var sockets: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw CocoaError(.fileReadUnknown) }
            let input = sockets[0], output = sockets[1]
            runtime.terminal.adopt(fd: input, owner: nil, release: { close(input); close(output) }, cwd: nil)
        }

        static var linkRequest: TerminalLinkRequest {
            TerminalLinkRequest(link: "https://example.invalid/page", params: [:], isExplicit: true)
        }

        func click() throws -> String {
            runtime.terminal.requestOpenLink(source: runtime.terminal.view, request: Self.linkRequest)
            return try readClick()
        }

        func readClick() throws -> String {
            let requests = try drain()
            XCTAssertEqual(requests.count, 1)
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(request["op"] as? String, "open_url")
            return try XCTUnwrap(request["id"] as? String)
        }

        func reply(_ id: String, ok: Bool = true) throws {
            runtime.guest.handle(try JSONSerialization.data(withJSONObject: ["id": id, "ok": ok]))
        }

        func drain() throws -> [[String: Any]] {
            let sent = DispatchSemaphore(value: 0)
            writer.afterPendingWrites { sent.signal() }
            XCTAssertEqual(sent.wait(timeout: .now() + 2), .success)
            var bytes = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = recv(peer, &buffer, buffer.count, MSG_DONTWAIT)
                if count < 0 && errno == EINTR { continue }
                if count < 0 && errno == EAGAIN { break }
                guard count > 0 else { throw CocoaError(.fileReadUnknown) }
                bytes.append(contentsOf: buffer.prefix(count))
            }
            return try bytes.split(separator: 10).map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
            }
        }
    }

    func testClipboardContextReadsKeyWindowThroughInjectedHook() throws {
        let model = try makeModel([config("cc01")])
        let log = HookLog()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        model.hostHooks = recordingHooks(log, window: window)
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))

        let context = model.clipboardOAuthCoordinator.context(for: rt)

        XCTAssertEqual(log.windowReads, 1)
        XCTAssertEqual(context.windowKey, window.isKeyWindow)
        XCTAssertTrue(context.isSelectedAccount)
    }

    func testDefaultHostHooksAreInertWithoutAnAppDelegate() throws {
        let model = try makeModel([config("cc01"), config("cc02")])
        XCTAssertNil(model.hostHooks.mainWindow())
        model.hostHooks.updateWorkspaceMenu()
        model.hostHooks.showMainWindow()
        let other = try XCTUnwrap(model.runtimes.first { $0.id != model.selectedID })
        model.selectedID = other.id
        XCTAssertEqual(model.selectedID, other.id)
    }

    func testAppDelegateBridgeFollowsItsOwnWindowWeakly() throws {
        let model = try makeModel([config("cc01")])
        var delegate: AppDelegate? = AppDelegate(model: model, exportDiagnosticsAction: { _ in })
        let hooks = AppHostHooks.bridging(try XCTUnwrap(delegate))
        XCTAssertNil(hooks.mainWindow(), "no window has been built yet")
        delegate = nil
        hooks.updateWorkspaceMenu()
        hooks.showMainWindow()
        XCTAssertNil(hooks.mainWindow())
    }

    func testSourceLintNoAppDelegateSingletonInModelOrCoordinators() throws {
        let kit = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit").standardizedFileURL
        for name in ["AppModel.swift", "DesktopAppCoordinator.swift", "PluginCoordinator.swift",
                     "ClipboardOAuthCoordinator.swift", "NetworkPolicyCoordinator.swift"] {
            let text = try String(contentsOf: kit.appendingPathComponent(name), encoding: .utf8)
            XCTAssertFalse(text.contains("AppDelegate.shared"), "\(name) must use AppModel.hostHooks")
        }
        let delegate = try String(contentsOf: kit.appendingPathComponent("AppDelegate.swift"), encoding: .utf8)
        let launch = try XCTUnwrap(delegate.range(of: "model = try AppModel(paths: paths)"))
        let afterLaunch = delegate[launch.upperBound...].prefix(900)
        XCTAssertTrue(afterLaunch.contains("model.hostHooks = .bridging(self)"), "AppDelegate wires the hooks at launch")
    }

    // MARK: coordinator boundaries

    func testNetworkPolicyCoordinatorBacksFacadeFlagging() throws {
        let model = try makeModel([config("env1", network: .fixedNode, ip: "198.51.100.10"),
                                   config("env2", network: .fixedNode, ip: "198.51.100.10")])
        let source = try XCTUnwrap(model.runtime(AccountID("env1")!))
        let peer = try XCTUnwrap(model.runtime(AccountID("env2")!))
        makeOnline(source)
        makeOnline(peer)
        let policy = model.networkPolicyCoordinator

        XCTAssertEqual(policy.otherOnlineFixedRuntimesSharingExitIP("198.51.100.10", excluding: source.id).map(\.id), [peer.id])
        model.requestFlagExitIP("198.51.100.10", reason: .kyc, from: source)
        guard case .flagExitIP(let prompt)? = model.dialog else { return XCTFail("same-exit peers prompt first") }
        XCTAssertEqual(prompt.affectedIDs, [peer.id])
        XCTAssertNil(policy.flaggedExitRecord(for: "198.51.100.10"), "nothing is written before the choice")

        model.dialog = nil
        XCTAssertEqual(policy.commitFlagExitIP(prompt, pauseAffected: false), 0)
        XCTAssertEqual(model.flaggedExitRecord(for: "198.51.100.10")?.reason, .kyc)
        XCTAssertEqual(model.flaggedExitRecords.keys.sorted(), ["198.51.100.10"])

        model.unflagExitIP("198.51.100.10")
        XCTAssertNil(policy.flaggedExitRecord(for: "198.51.100.10"))
        XCTAssertEqual(model.toast?.message, "已清除出口 IP 风险标记")
    }

    func testNetworkPolicyCoordinatorRefusesWhileQuitting() throws {
        let model = try makeModel([config("env1", network: .fixedNode, ip: "198.51.100.10")])
        let source = try XCTUnwrap(model.runtime(AccountID("env1")!))
        let stopped = expectation(description: "quit")
        model.stopAll { stopped.fulfill() }
        wait(for: [stopped], timeout: 5)
        model.requestFlagExitIP("198.51.100.10", reason: .kyc, from: source)
        XCTAssertEqual(model.networkPolicyCoordinator.commitFlagExitIP(ip: "198.51.100.10", reason: .kyc,
                                                                        pauseAffected: false), 0)
        XCTAssertTrue(model.flaggedExitRecords.isEmpty)
    }

    func testClipboardOAuthCoordinatorTracksProgrammaticFocusAndGesture() throws {
        let model = try makeModel([config("cc01")])
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.clipboardOAuthCoordinator.hostPasteboard = { board }
        let clipboard = model.clipboardOAuthCoordinator

        clipboard.programmaticFocus(rt)
        XCTAssertEqual(model.clipboardPaused, [rt.id])
        model.noteUserGesture(rt)
        XCTAssertTrue(model.clipboardPaused.isEmpty)

        rt.browserOpened = true
        model.dismissBrowserOpened(rt)
        XCTAssertFalse(rt.browserOpened)
        XCTAssertNil(model.toast)
    }

    func testDesktopAndPluginCoordinatorsReportUpdateActivity() throws {
        let model = try makeModel([config("cc01")])
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        XCTAssertNil(model.desktopCoordinator.activityDescription)
        XCTAssertNil(model.pluginCoordinator.activityDescription)
        XCTAssertNil(model.updateActivitySnapshot().desktopAppActivity)
        XCTAssertNil(model.updateActivitySnapshot().pluginActivity)

        model.desktopActions[ObjectIdentifier(rt)] = DesktopAppAction(work: .upgrading)
        XCTAssertEqual(model.desktopCoordinator.activityDescription, "更新桌面应用")
        XCTAssertEqual(model.updateActivitySnapshot().desktopAppActivity, "更新桌面应用")
    }

    func testDesktopCoordinatorKeepsReinstallRowVisible() throws {
        let model = try makeModel([config("cc01")])
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        XCTAssertFalse(model.desktopRowVisible(for: rt))
        model.markDesktopReinstall(rt.id)
        XCTAssertTrue(model.desktopCoordinator.desktopRowVisible(for: rt))
        XCTAssertTrue(model.desktopRowVisible(for: rt))
    }

    func testPluginCoordinatorIgnoresAStaleRuntime() async throws {
        let model = try makeModel([config("cc01")])
        let stale = AccountRuntime(config: config("cc01"), store: model.store)
        model.setPlugin("example.service", enabled: true, for: stale)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertNil(model.dialog, "a runtime that is no longer the model's own is ignored")
    }
}

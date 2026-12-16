import AppKit
import CCHCore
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

    func testOAuthURLShowsMainWindowThroughInjectedHook() throws {
        let model = try makeModel([config("cc01"), config("cc02")])
        let log = HookLog()
        model.hostHooks = recordingHooks(log)
        let rt = try XCTUnwrap(model.runtime(AccountID("cc02")!))
        makeOnline(rt)
        let deliver = try XCTUnwrap(rt.onGuestEvent)

        deliver(rt, .oauthURL("https://claude.ai/oauth/authorize"))

        XCTAssertEqual(log.showMainWindow, 1)
        XCTAssertEqual(model.selectedID, rt.id)
        XCTAssertEqual(model.oauthPending, rt.id)
        XCTAssertEqual(model.tab, .browser)
        XCTAssertTrue(model.clipboardPaused.contains(rt.id), "oauth_url is a programmatic focus")

        model.cancelOAuth()
        XCTAssertNil(model.oauthPending)
        XCTAssertEqual(model.tab, .terminal)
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
        let clipboard = model.clipboardOAuthCoordinator

        clipboard.programmaticFocus(rt)
        XCTAssertEqual(model.clipboardPaused, [rt.id])
        model.noteUserGesture(rt)
        XCTAssertTrue(model.clipboardPaused.isEmpty)

        model.oauthPending = rt.id
        model.finishOAuth(rt)
        XCTAssertNil(model.oauthPending)
        XCTAssertEqual(model.toast?.message, "\(rt.config.displayName) 已登录")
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

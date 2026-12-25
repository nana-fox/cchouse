import AppKit
@testable import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class GuestDisplayHostTests: XCTestCase {
    private typealias DesktopFixture = DesktopPackageRecoveryTests.Fixture
    private let desktopCapabilities = [DesktopGuest.controlCapability, DesktopGuest.appsCapability]
    private var root: URL!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        root = URL(fileURLWithPath: "/tmp/cch-host-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private final class TrackingWindow: NSWindow {
        var keyWindowOverride = true
        var miniaturizedOverride = false
        var firstResponderRequests: [NSResponder?] = []
        var acceptFirstResponder = true
        var simulatedFirstResponder: NSResponder?

        override var isKeyWindow: Bool { keyWindowOverride }
        override var isMiniaturized: Bool { miniaturizedOverride }
        override var firstResponder: NSResponder? { simulatedFirstResponder ?? super.firstResponder }

        override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
            firstResponderRequests.append(responder)
            guard acceptFirstResponder else { return false }
            simulatedFirstResponder = responder
            return true
        }
    }

    private func makeWindow() -> TrackingWindow {
        let window = TrackingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func makeModel(ids: [String] = ["cc01"], subdir: String? = nil) throws -> AppModel {
        let dir = subdir.map { root.appendingPathComponent($0) } ?? root!
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let paths = CCHPaths(root: dir)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        for id in ids {
            let accountID = AccountID(id)!
            let config = AccountConfig(
                id: accountID,
                displayName: "环境 \(id)",
                macAddress: "02:11:22:33:44:55",
                cpus: 2,
                memoryMiB: 2048,
                network: .hostDirect,
                proxy: nil,
                lastProbe: nil,
                machineIdB64: "AAAA"
            )
            try FileManager.default.createDirectory(at: paths.accountDir(accountID), withIntermediateDirectories: true)
            try store.save(config)
        }
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        addTeardownBlock { model.shutdownControl() }
        return model
    }

    private func makeOnline(_ rt: AccountRuntime) {
        let attempt = rt.beginStartAttempt(mode: rt.mode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
    }

    private func configureDesktopAppWindow(_ rt: AccountRuntime, model: AppModel) throws -> String {
        let instance = DesktopGuest.newID()
        rt.desktopAppProjection.installed = try DesktopGuest.Entry(.init([
            "app_id": .string(DesktopGuest.appID),
            "install_state": .string("installed"),
            "run_state": .string("running"),
            "has_window": .bool(true),
            "instance_id": .string(instance),
            "app_version": .string("1.0"),
            "manifest_sha256": .string(String(repeating: "a", count: 64)),
        ]))
        rt.desktopAppProjection.guest = try DesktopGuest.State(.init([
            "policy_generation": .unsigned(1),
            "device": .string("ready"),
            "resource": .string("ready"),
            "session": .string("ready"),
            "entries": .array([]),
        ]))
        rt.desktopAppProjection.admission = .available
        rt.desktopAppProjection.focus = .app(instance: instance)
        model.desktopPreview = .init(account: rt.id, installed: true, window: true)
        return instance
    }

    private func eventually(timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }

    private func handshakeWithAppWindow(_ f: DesktopFixture, instance: String) async throws {
        f.ping(capabilities: desktopCapabilities, build: nil)
        try await f.guest.handshake(installed: true, window: instance)
        _ = try await f.guest.request("desktop_policy")
        try await eventually { f.runtime.desktopApps.hasControl && f.runtime.desktopAppProjection.installed?.hasWindow == true }
    }

    private func focusReplyPayload(focusID: String, target: String, instance: String? = nil) -> [String: Any] {
        var focus: [String: Any] = ["target": target]
        if target == "app", let instance {
            focus["app_id"] = DesktopGuest.appID
            focus["instance_id"] = instance
        }
        return ["focus_id": focusID, "focus": focus]
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func findDisplayHosts(in root: NSView) -> [GuestDisplayHost] {
        var result: [GuestDisplayHost] = []
        if let host = root as? GuestDisplayHost {
            result.append(host)
        }
        for sub in root.subviews {
            result.append(contentsOf: findDisplayHosts(in: sub))
        }
        return result
    }

    private func pumpUntil(timeout: TimeInterval = 2.0, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
    }

    // MARK: 1. S1–S5 live SwiftUI WorkspaceView + NSWindow regression tests

    func testS1ThroughS5LiveWorkspaceSwitchNeverLeavesBlankDisplayHost() throws {
        // Replays the exact S1–S5 baseline reproduction paths (including forced withAnimation stress)
        // against real NSHostingView(WorkspaceView) + NSWindow to prove Chain A is eliminated.
        let scenarios: [(name: String, forceAnimation: Bool, flipDelay: TimeInterval, extraRTDelay: TimeInterval?, bounce: Bool)] = [
            ("S1_withAnim_focusFlip_0ms", true, 0.0, nil, false),
            ("S2_withAnim_focusFlip_30ms", true, 0.03, nil, false),
            ("S3_withAnim_focusFlip_30ms_extraRT_30ms", true, 0.03, 0.03, false),
            ("S4_withAnim_focusFlip_100ms_extraRT_30ms", true, 0.10, 0.03, false),
            ("S5_withAnim_rapidBounce_20ms", true, 0.02, nil, true),
            ("S6_noAnim_focusFlip_0ms", false, 0.0, nil, false),
        ]

        for scenario in scenarios {
            let model = try makeModel(subdir: scenario.name)
            let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
            makeOnline(rt)
            let instance = try configureDesktopAppWindow(rt, model: model)
            model.tab = .application

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let contentView = try XCTUnwrap(window.contentView)
            let hosting = NSHostingView(rootView: WorkspaceView(rt: rt).environmentObject(model))
            hosting.frame = contentView.bounds
            hosting.autoresizingMask = [.width, .height]
            contentView.addSubview(hosting)
            window.orderBack(nil)
            defer { window.orderOut(nil) }

            hosting.layoutSubtreeIfNeeded()
            pumpUntil(timeout: 2.0) {
                hosting.layoutSubtreeIfNeeded()
                return rt.vmView?.window === window
            }
            XCTAssertNotNil(rt.vmView?.window, "\(scenario.name): initial application mount failed")

            func switchTab(_ tab: AppModel.Tab) {
                if scenario.forceAnimation {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                        model.setTab(tab, focusGuest: false)
                    }
                } else {
                    model.setTab(tab, focusGuest: false)
                }
            }

            if scenario.bounce {
                switchTab(.browser)
                pump(scenario.flipDelay)
                rt.desktopAppProjection.focus = .browser
                pump(0.04)
                switchTab(.application)
                rt.desktopAppProjection.focus = .app(instance: instance)
                pump(0.04)
                switchTab(.browser)
                pump(scenario.flipDelay)
                rt.desktopAppProjection.focus = .browser
            } else {
                switchTab(.browser)
                if scenario.flipDelay > 0 { pump(scenario.flipDelay) }
                rt.desktopAppProjection.focus = .browser
                if let extraDelay = scenario.extraRTDelay {
                    pump(extraDelay)
                    rt.externalSessions += 1
                }
            }

            pumpUntil(timeout: 2.0) {
                hosting.layoutSubtreeIfNeeded()
                let hosts = findDisplayHosts(in: contentView)
                return hosts.count == 1 && hosts.first?.sourceTab == .browser && rt.vmView?.superview === hosts.first
            }
            // Keep pumping after the spring finishes to verify a late old-host teardown never steals/detaches vmView.
            pump(0.25)
            hosting.layoutSubtreeIfNeeded()

            let liveHosts = findDisplayHosts(in: contentView)
            let vmView = try XCTUnwrap(rt.vmView, "\(scenario.name): vmView missing")
            XCTAssertEqual(liveHosts.count, 1,
                           "\(scenario.name): expected 1 live browser host (tab=\(model.visibleTab), focus=\(rt.desktopAppProjection.focus), hosts=\(liveHosts.map(\.sourceTab)))")
            let liveHost = try XCTUnwrap(liveHosts.first)
            XCTAssertEqual(liveHost.sourceTab, .browser, scenario.name)
            XCTAssertTrue(vmView.superview === liveHost, "\(scenario.name): vmView must remain inside liveHost (not stolen/detached)")
            XCTAssertTrue(vmView.window === window, "\(scenario.name): vmView.window must be non-nil")
            XCTAssertGreaterThan(vmView.bounds.width, 0, scenario.name)
            XCTAssertGreaterThan(vmView.bounds.height, 0, scenario.name)
        }
    }

    // MARK: 2. Off-window makeNSView, P1-A late-exit safety, P2 proactive handoff

    func testMakeNSViewOffWindowDoesNotStealAndOldHostUpdateOrExitCannotReclaim() throws {
        let model = try makeModel()
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        makeOnline(rt)
        model.tab = .browser

        var deferredFocus: [() -> Void] = []
        rt.displayHostCoordinator.scheduleFocus = { deferredFocus.append($0) }

        let window = makeWindow()
        let contentView = try XCTUnwrap(window.contentView)

        let oldHost = GuestDisplayHost(runtime: rt, sourceTab: .browser, model: model)
        XCTAssertNil(rt.vmView?.superview, "off-window makeNSView must not steal or mount vmView")
        contentView.addSubview(oldHost)
        let vmView = try XCTUnwrap(rt.vmView)
        XCTAssertTrue(vmView.superview === oldHost)
        XCTAssertTrue(vmView.window === window)
        XCTAssertEqual(deferredFocus.count, 1)

        // New host created off-window: must NOT steal
        let newHost = GuestDisplayHost(runtime: rt, sourceTab: .browser, model: model)
        XCTAssertTrue(vmView.superview === oldHost, "off-window newHost must not steal vmView")
        XCTAssertTrue(vmView.window === window)

        // New host enters window: takes ownership by higher mountGeneration
        contentView.addSubview(newHost)
        XCTAssertTrue(vmView.superview === newHost)
        XCTAssertTrue(vmView.window === window)
        XCTAssertEqual(deferredFocus.count, 2)

        // Old host receives late updateNSView: must NOT reclaim vmView
        oldHost.bind(runtime: rt, sourceTab: .browser)
        XCTAssertTrue(vmView.superview === newHost)
        XCTAssertTrue(vmView.window === window)

        // Old host leaves window and dismantles: must NOT detach newHost's vmView
        oldHost.removeFromSuperview()
        XCTAssertTrue(vmView.superview === newHost)
        XCTAssertTrue(vmView.window === window)

        oldHost.dismantle()
        XCTAssertTrue(vmView.superview === newHost)
        XCTAssertTrue(vmView.window === window)
    }

    func testLateExitingOldHostDoesNotClearNewHostActiveInputAndComposition() throws {
        // P1-A: once newHost holds vmView, oldHost leaving window / dismantling must NOT
        // invoke invalidateShortcutRouting() and wipe keys or IME composition on newHost.
        let model = try makeModel()
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        makeOnline(rt)
        model.tab = .browser

        let window = makeWindow()
        let contentView = try XCTUnwrap(window.contentView)

        let oldHost = GuestDisplayHost(runtime: rt, sourceTab: .browser, model: model)
        contentView.addSubview(oldHost)
        let newHost = GuestDisplayHost(runtime: rt, sourceTab: .browser, model: model)
        contentView.addSubview(newHost)

        let vmView = try XCTUnwrap(rt.vmView)
        XCTAssertTrue(vmView.superview === newHost)
        XCTAssertTrue(rt.displayHostCoordinator.currentHolder === newHost)

        vmView.inputRuntimeOverride = rt
        rt.applyIMEState(.init(available: true, active: true, password: false, x: 0, y: 0, width: 0, height: 0, generation: 1))

        var hidEvents: [(NSEvent.EventType, UInt16)] = []
        vmView.hidEventSink = { hidEvents.append(($0.type, $0.keyCode)) }

        // User starts typing and holding a key inside newHost
        let down = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "c",
            charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8
        ))
        vmView.keyDown(with: down)
        vmView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(hidEvents.count, 1)
        XCTAssertTrue(vmView.hasMarkedText())

        // Old host exits window and dismantles AFTER newHost already took ownership
        oldHost.removeFromSuperview()
        oldHost.dismantle()

        XCTAssertTrue(vmView.superview === newHost, "vmView stays in newHost")
        XCTAssertTrue(vmView.hasMarkedText(), "P1-A: late oldHost exit must not discard newHost IME composition")
        XCTAssertFalse(hidEvents.contains(where: { $0.0 == .keyUp }),
                       "P1-A: late oldHost exit must not synthesize keyUp for newHost's held key")
    }

    func testCurrentHolderDismantleOrExitProactivelyHandsOffToNextEligibleInWindowHost() throws {
        // P2: when the current holder leaves window or dismantles, coordinator must proactively
        // hand vmView to the next eligible in-window host immediately without waiting for updateNSView.
        let model = try makeModel()
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        makeOnline(rt)
        model.tab = .browser

        let window = makeWindow()
        let contentView = try XCTUnwrap(window.contentView)

        let hostA = GuestDisplayHost(runtime: rt, sourceTab: .browser, model: model)
        contentView.addSubview(hostA)
        let hostB = GuestDisplayHost(runtime: rt, sourceTab: .browser, model: model)
        contentView.addSubview(hostB)

        let vmView = try XCTUnwrap(rt.vmView)
        XCTAssertTrue(vmView.superview === hostB)

        // Current holder hostB leaves window -> must proactively hand off to hostA immediately
        hostB.removeFromSuperview()
        XCTAssertTrue(vmView.superview === hostA, "proactive handoff on current holder window exit")
        XCTAssertTrue(vmView.window === window)

        // Re-enter hostB (takes over again), then dismantle hostB -> must proactively hand off to hostA
        contentView.addSubview(hostB)
        XCTAssertTrue(vmView.superview === hostB)
        hostB.dismantle()
        XCTAssertTrue(vmView.superview === hostA, "proactive handoff on current holder dismantle")
        XCTAssertTrue(vmView.window === window)
    }

    func testDuplicateUnregisterDualAccountSwitchAndWindowCloseReopen() throws {
        let model = try makeModel(ids: ["cc01", "cc02"])
        let rt1 = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        let rt2 = try XCTUnwrap(model.runtime(AccountID("cc02")!))
        makeOnline(rt1)
        makeOnline(rt2)
        model.selectedID = rt1.id
        model.tab = .browser

        let window1 = makeWindow()
        let contentView1 = try XCTUnwrap(window1.contentView)

        let host1 = GuestDisplayHost(runtime: rt1, sourceTab: .browser, model: model)
        contentView1.addSubview(host1)
        let vmView1 = try XCTUnwrap(rt1.vmView)
        XCTAssertTrue(vmView1.superview === host1)

        // Rapid dual-account switch: cc01 -> cc02 -> cc01 + rebind host2 to rt1
        model.selectedID = rt2.id
        let host2 = GuestDisplayHost(runtime: rt2, sourceTab: .browser, model: model)
        contentView1.addSubview(host2)
        let vmView2 = try XCTUnwrap(rt2.vmView)
        XCTAssertTrue(vmView2.superview === host2)
        XCTAssertFalse(vmView1 === vmView2)

        host1.bind(runtime: rt1, sourceTab: .browser)
        XCTAssertNil(vmView1.superview)
        XCTAssertTrue(vmView2.superview === host2)

        model.selectedID = rt1.id
        host2.bind(runtime: rt1, sourceTab: .browser)
        XCTAssertNil(vmView2.superview, "rebinding host2 from rt2 to rt1 must detach rt2's vmView")
        XCTAssertTrue(vmView1.superview === host2)
        XCTAssertEqual(rt2.displayHostCoordinator.registeredHostCountForTesting, 0)

        // Duplicate dismantle on host1 is idempotent and does not disturb host2
        host1.dismantle()
        host1.dismantle()
        rt1.displayHostCoordinator.unregister(host1, runtime: rt1, model: model)
        XCTAssertTrue(vmView1.superview === host2)
        XCTAssertEqual(rt1.displayHostCoordinator.registeredHostCountForTesting, 1)

        // Window close -> unique host leaves window; window reopen -> re-enters window and restores mount
        host2.removeFromSuperview()
        XCTAssertNil(vmView1.superview)
        XCTAssertNil(vmView1.window)

        let window2 = makeWindow()
        window2.contentView?.addSubview(host2)
        XCTAssertTrue(vmView1.superview === host2)
        XCTAssertTrue(vmView1.window === window2)
    }

    // MARK: 3. P1-B Focus guard, IME toggle guard & leaving valid page cleanup

    func testFocusGuardAllowsNonKeyWindowPresetAndBlocksIMEAndSheetAndDialog() throws {
        let model = try makeModel()
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        makeOnline(rt)
        model.tab = .browser

        var deferredFocus: [() -> Void] = []
        rt.displayHostCoordinator.scheduleFocus = { deferredFocus.append($0) }

        let window = makeWindow()
        let contentView = try XCTUnwrap(window.contentView)
        let otherResponder = NSView(frame: .zero)
        contentView.addSubview(otherResponder)
        window.simulatedFirstResponder = otherResponder

        // IME open during mount: view mounts, but focus must NOT be stolen
        model.imeVisible = true
        let host = GuestDisplayHost(runtime: rt, sourceTab: .browser, model: model)
        contentView.addSubview(host)
        let vmView = try XCTUnwrap(rt.vmView)
        XCTAssertTrue(vmView.superview === host)
        XCTAssertEqual(deferredFocus.count, 1)
        deferredFocus.removeFirst()()
        XCTAssertTrue(window.firstResponderRequests.isEmpty, "must not steal first responder while IME is visible")

        // Repeated updateNSView without reparenting must NOT schedule focus
        model.imeVisible = false
        host.bind(runtime: rt, sourceTab: .browser)
        XCTAssertTrue(deferredFocus.isEmpty)

        // Sheet and dialog still block focus
        model.sheet = .preferences
        XCTAssertFalse(model.focusWorkspaceViewIfAllowed(vmView, for: rt, targetTab: .browser))
        model.sheet = nil

        model.dialog = .error("err")
        XCTAssertFalse(model.focusWorkspaceViewIfAllowed(vmView, for: rt, targetTab: .browser))
        model.dialog = nil
        XCTAssertTrue(window.firstResponderRequests.isEmpty)

        // P1-B: non-key / miniaturized window MUST STILL allow presetting firstResponder
        window.keyWindowOverride = false
        window.miniaturizedOverride = true
        XCTAssertTrue(model.focusWorkspaceViewIfAllowed(vmView, for: rt, targetTab: .browser),
                      "P1-B: non-key window must be allowed to preset firstResponder")
        XCTAssertEqual(window.firstResponderRequests.count, 1)
        XCTAssertTrue(window.firstResponder === vmView)

        // Already focused: does not call makeFirstResponder again
        XCTAssertTrue(model.focusWorkspaceViewIfAllowed(vmView, for: rt, targetTab: .browser))
        XCTAssertEqual(window.firstResponderRequests.count, 1)

        // Terminal guard works independently via targetTab: .terminal
        let terminalView = rt.terminal.view
        contentView.addSubview(terminalView)
        XCTAssertFalse(model.focusTerminalIfAllowed(terminalView, for: rt.terminal))
        model.tab = .terminal
        XCTAssertTrue(model.focusTerminalIfAllowed(terminalView, for: rt.terminal))
        XCTAssertTrue(window.firstResponder === terminalView)
        XCTAssertFalse(model.focusWorkspaceViewIfAllowed(vmView, for: rt, targetTab: .browser))
    }

    func testToggleIMEBlockedOnBrowserAppFocusOverlayAndSendIMEFailureRespectsDialog() throws {
        let model = try makeModel()
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        makeOnline(rt)
        let instance = try configureDesktopAppWindow(rt, model: model)
        model.tab = .browser
        rt.desktopAppProjection.focus = .app(instance: instance)

        // While browser tab is showing BootOverlay / fallback because focus == .app, toggleIME must not open IME bar
        model.toggleIME()
        XCTAssertFalse(model.imeVisible, "toggleIME must not open IME bar over browser app-focus overlay/fallback")

        // Once focus returns to .browser, toggleIME works normally
        rt.desktopAppProjection.focus = .browser
        let window = makeWindow()
        let host = GuestDisplayHost(runtime: rt, sourceTab: .browser, model: model)
        window.contentView?.addSubview(host)
        window.firstResponderRequests.removeAll()

        model.toggleIME()
        XCTAssertTrue(model.imeVisible)

        // sendIME with disconnected guest fails synchronously -> sets dialog -> must NOT steal firstResponder
        model.sendIME("你好")
        XCTAssertNotNil(model.dialog)
        XCTAssertFalse(model.imeVisible)
        XCTAssertTrue(window.firstResponderRequests.isEmpty, "sendIME failure setting dialog must not steal first responder")
    }

    /// Issue #662: the 「cchouse」 menu item and ⌘⇧I are the only ways to the input bar, and share one gate.
    func testIMEBarMenuItemOpensOnlyOverAUsableGuestPage() throws {
        _ = NSApplication.shared
        let model = try makeModel()
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        let delegate = AppDelegate(model: model) { _ in }
        let menu = try XCTUnwrap(delegate.buildMainMenu().items.first?.submenu)
        let item = try XCTUnwrap(menu.item(withTitle: "中文输入条"))
        XCTAssertEqual(item.keyEquivalent, "i")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .shift])
        func click() { _ = delegate.perform(item.action, with: item) }
        func assertBlocked(_ message: String, line: UInt = #line) {
            XCTAssertFalse(delegate.validateMenuItem(item), message, line: line)
            click()
            XCTAssertFalse(model.imeVisible, message, line: line)
        }

        model.tab = .browser
        assertBlocked("stopped environment")
        makeOnline(rt)
        for tab in [AppModel.Tab.overview, .terminal, .application] {
            model.tab = tab
            assertBlocked("\(tab) shows no guest page")
        }

        model.tab = .browser
        XCTAssertTrue(delegate.validateMenuItem(item))
        XCTAssertEqual(item.state, .off)
        click()
        XCTAssertTrue(model.imeVisible)
        XCTAssertTrue(delegate.validateMenuItem(item))
        XCTAssertEqual(item.state, .on)

        // ⌘⇧I still held once the bar took the focus: its repeats reach the menu and must not close the bar.
        let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 34, keyDown: true))
        cg.flags = [.maskCommand, .maskShift]
        cg.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        NSApp.postEvent(try XCTUnwrap(NSEvent(cgEvent: cg)), atStart: true)
        XCTAssertEqual(NSApp.nextEvent(matching: .keyDown, until: nil, inMode: .default, dequeue: true)?.isARepeat, true)
        click()
        XCTAssertTrue(model.imeVisible, "auto-repeat does not toggle again")
        cg.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        NSApp.postEvent(try XCTUnwrap(NSEvent(cgEvent: cg)), atStart: true)
        XCTAssertEqual(NSApp.nextEvent(matching: .keyDown, until: nil, inMode: .default, dequeue: true)?.isARepeat, false)
        click()
        XCTAssertFalse(model.imeVisible)

        model.sheet = .preferences
        assertBlocked("open sheet")
        model.sheet = nil
        rt.bootText = "正在启动…"
        assertBlocked("boot overlay")
        rt.bootText = nil

        // Every network scrim (wake verification, initial connect, disconnect) covers the page.
        rt.bootedMode = .fixedNode
        rt.netConnected = false
        XCTAssertEqual(rt.fixedNetworkDisplayState, .disconnected)
        assertBlocked("disconnect scrim")
        rt.hostOutageReason = .sleep
        rt.reconnecting = true
        XCTAssertEqual(rt.fixedNetworkDisplayState, .wakeVerifying)
        assertBlocked("wake verification scrim")
        rt.hostOutageReason = nil
        rt.reconnecting = false
        rt.initialConnectAttempt = .init(vmID: try XCTUnwrap(rt.readyVM), requestToken: UUID(),
                                         generation: rt.netGeneration, deadline: ContinuousClock.now + .seconds(60))
        XCTAssertEqual(rt.fixedNetworkDisplayState, .connecting)
        assertBlocked("initial connect scrim")
        rt.clearInitialConnect()
        rt.netConnected = true
        XCTAssertTrue(delegate.validateMenuItem(item))

        _ = try configureDesktopAppWindow(rt, model: model)
        assertBlocked("browser page while the desktop app has the guest focus")
        model.tab = .application
        XCTAssertTrue(delegate.validateMenuItem(item))
        click()
        XCTAssertTrue(model.imeVisible)
    }

    /// Shutting down leaves the guest page without a tab click: the bar must not stay open (menu ticked) behind it.
    func testShutdownClosesTheIMEBarOnBothGuestPages() async throws {
        let model = try makeModel()
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        let item = NSMenuItem(title: "", action: NSSelectorFromString("toggleIME"), keyEquivalent: "")
        let delegate = AppDelegate(model: model) { _ in }
        for tab in [AppModel.Tab.browser, .application] {
            makeOnline(rt)
            if tab == .application { _ = try configureDesktopAppWindow(rt, model: model) }
            model.tab = tab
            model.toggleIME()
            // Let the changes above settle: a usable page keeps its bar.
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(model.imeVisible, "\(tab)")

            rt.vmState = .stopping
            try await eventually { !model.imeVisible }
            XCTAssertEqual(model.visibleTab, tab == .application ? .overview : tab)
            XCTAssertFalse(delegate.validateMenuItem(item))
            XCTAssertEqual(item.state, .off, "\(tab)")
            rt.teardown(error: nil)
        }
    }

    func testLeavingValidPageReleasesHeldKeysAndClearsComposition() throws {
        let model = try makeModel()
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        makeOnline(rt)
        model.tab = .browser

        let window = makeWindow()
        let host = GuestDisplayHost(runtime: rt, sourceTab: .browser, model: model)
        window.contentView?.addSubview(host)
        let vmView = try XCTUnwrap(rt.vmView)
        vmView.inputRuntimeOverride = rt
        rt.applyIMEState(.init(available: true, active: true, password: false, x: 0, y: 0, width: 0, height: 0, generation: 1))

        var hidEvents: [(NSEvent.EventType, UInt16)] = []
        vmView.hidEventSink = { hidEvents.append(($0.type, $0.keyCode)) }

        let down = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "c",
            charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8
        ))
        vmView.keyDown(with: down)
        vmView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))

        model.tab = .overview
        host.bind(runtime: rt, sourceTab: .browser)

        XCTAssertNil(vmView.superview)
        XCTAssertFalse(vmView.hasMarkedText())
        XCTAssertTrue(hidEvents.contains(where: { $0.0 == .keyUp && $0.1 == 8 }))
    }

    // MARK: 4. Desktop focus RPC verification, early-exit fallback, retry & deadline

    func testEarlyExitWithAppFocusSurfacesActionableFallbackImmediately() throws {
        let model = try makeModel()
        let rt = try XCTUnwrap(model.runtime(AccountID("cc01")!))
        makeOnline(rt)
        let instance = try configureDesktopAppWindow(rt, model: model)

        // Early exit 1: guest == nil while focus == .app
        rt.desktopAppProjection.guest = nil
        model.setTab(.browser)
        XCTAssertTrue(model.desktopCoordinator.hasBrowserFocusSwitchFailure(for: rt),
                      "early exit with guest == nil and focus == .app must surface fallback instead of infinite spinner")
        XCTAssertEqual(rt.desktopAppProjection.focus, .app(instance: instance))

        // Clicking 「返回应用」 clears fallback and returns to .application
        model.setTab(.application)
        XCTAssertFalse(model.desktopCoordinator.hasBrowserFocusSwitchFailure(for: rt))
        XCTAssertEqual(model.tab, .application)

        // Early exit 2: vmState != .running (e.g. .starting) while focus == .app
        rt.vmState = .starting
        rt.desktopAppProjection.focus = .app(instance: instance)
        model.setTab(.browser)
        XCTAssertTrue(model.desktopCoordinator.hasBrowserFocusSwitchFailure(for: rt),
                      "early exit with vmState != .running and focus == .app must surface fallback")
    }

    func testBrowserSwitchWrongFocusRetriesOnceThenPresentsFallbackAndAllowsRetry() async throws {
        let f = try DesktopFixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime
        let instance = DesktopGuest.newID()
        try await handshakeWithAppWindow(f, instance: instance)

        model.desktopCoordinator.focusSwitchTimeout = .seconds(3)
        model.desktopCoordinator.focusSwitchRetryDelay = .milliseconds(30)

        model.setTab(.application)
        let appReq = try await f.guest.request("desktop_activate")
        try await f.guest.reply(
            appReq,
            focusReplyPayload(focusID: try XCTUnwrap(appReq["focus_id"]?.string), target: "app", instance: instance)
        )
        try await eventually { rt.desktopAppProjection.focus == .app(instance: instance) }

        model.setTab(.browser)
        let attempt1 = try await f.guest.request("desktop_activate")
        XCTAssertEqual(attempt1["target"]?.string, "browser")
        try await f.guest.reply(
            attempt1,
            focusReplyPayload(focusID: try XCTUnwrap(attempt1["focus_id"]?.string), target: "app", instance: instance)
        )

        let attempt2 = try await f.guest.request("desktop_activate")
        XCTAssertEqual(attempt2["target"]?.string, "browser")
        try await f.guest.reply(
            attempt2,
            focusReplyPayload(focusID: try XCTUnwrap(attempt2["focus_id"]?.string), target: "app", instance: instance)
        )

        try await eventually { model.desktopCoordinator.hasBrowserFocusSwitchFailure(for: rt) }
        XCTAssertEqual(rt.desktopAppProjection.focus, .app(instance: instance))

        let extra = try await f.guest.drain()
        XCTAssertFalse(extra.contains("desktop_activate"), "must retry at most once: \(extra)")

        // User clicks 「重试」 -> clears failure and succeeds when guest returns .browser
        model.desktopCoordinator.focusDesktopWorkspace(.browser, in: rt)
        XCTAssertFalse(model.desktopCoordinator.hasBrowserFocusSwitchFailure(for: rt))
        let retryReq = try await f.guest.request("desktop_activate")
        try await f.guest.reply(
            retryReq,
            focusReplyPayload(focusID: try XCTUnwrap(retryReq["focus_id"]?.string), target: "browser")
        )
        try await eventually { rt.desktopAppProjection.focus == .browser }
        XCTAssertFalse(model.desktopCoordinator.hasBrowserFocusSwitchFailure(for: rt))
    }

    func testFollowDesktopFocusSuppressedDuringRetryBackoffAndUserTabSwitchCancelsRetry() async throws {
        let f = try DesktopFixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime
        let instance = DesktopGuest.newID()
        try await handshakeWithAppWindow(f, instance: instance)

        model.desktopCoordinator.focusSwitchTimeout = .seconds(4)
        model.desktopCoordinator.focusSwitchRetryDelay = .milliseconds(400)

        model.setTab(.application)
        let appReq = try await f.guest.request("desktop_activate")
        try await f.guest.reply(
            appReq,
            focusReplyPayload(focusID: try XCTUnwrap(appReq["focus_id"]?.string), target: "app", instance: instance)
        )
        try await eventually { rt.desktopAppProjection.focus == .app(instance: instance) }

        // Part A: unsolicited onFocus during retry backoff must NOT yank tab via followDesktopFocus,
        // and must stop retry cleanly while exposing fallback if focus remains .app.
        let enteredBackoff1 = expectation(description: "entered backoff 1")
        let (stream1, cont1) = AsyncStream<Void>.makeStream()
        model.desktopCoordinator.focusSwitchSleep = { duration in
            if duration == .milliseconds(400) {
                enteredBackoff1.fulfill()
                for await _ in stream1 {}
                try Task.checkCancellation()
            } else {
                try await Task.sleep(for: duration, clock: .continuous)
            }
        }

        model.setTab(.browser)
        let req1 = try await f.guest.request("desktop_activate")
        try await f.guest.reply(
            req1,
            focusReplyPayload(focusID: try XCTUnwrap(req1["focus_id"]?.string), target: "app", instance: instance)
        )
        await fulfillment(of: [enteredBackoff1], timeout: 3)

        // Unsolicited no-id focus event arrives during retry backoff
        rt.desktopApps.onFocus?(.app(instance: instance))
        cont1.finish()
        XCTAssertEqual(model.tab, .browser, "followDesktopFocus must be suppressed during retry backoff")
        XCTAssertTrue(model.desktopCoordinator.hasBrowserFocusSwitchFailure(for: rt))
        let traffic1 = try await f.guest.drain()
        XCTAssertFalse(traffic1.contains("desktop_activate"), "unsolicited focus must cancel superseded retry: \(traffic1)")

        // Part B: user switches back to .application during backoff -> cancels retry and clears failure
        let enteredBackoff2 = expectation(description: "entered backoff 2")
        let (stream2, cont2) = AsyncStream<Void>.makeStream()
        model.desktopCoordinator.focusSwitchSleep = { duration in
            if duration == .milliseconds(400) {
                enteredBackoff2.fulfill()
                for await _ in stream2 {}
                try Task.checkCancellation()
            } else {
                try await Task.sleep(for: duration, clock: .continuous)
            }
        }

        model.desktopCoordinator.focusDesktopWorkspace(.browser, in: rt)
        let req2 = try await f.guest.request("desktop_activate")
        try await f.guest.reply(
            req2,
            focusReplyPayload(focusID: try XCTUnwrap(req2["focus_id"]?.string), target: "app", instance: instance)
        )
        await fulfillment(of: [enteredBackoff2], timeout: 3)

        model.setTab(.application, focusGuest: false)
        cont2.finish()

        let traffic2 = try await f.guest.drain()
        XCTAssertFalse(traffic2.contains("desktop_activate"), "switching back to .application must cancel attempt 2: \(traffic2)")
        XCTAssertFalse(model.desktopCoordinator.hasBrowserFocusSwitchFailure(for: rt))
        XCTAssertEqual(model.tab, .application)
    }

    func testLateStaleFocusReplyIgnoredAndTotalDeadlinePresentsFallback() async throws {
        let f = try DesktopFixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime
        let instance = DesktopGuest.newID()
        try await handshakeWithAppWindow(f, instance: instance)

        model.setTab(.application)
        let appReq = try await f.guest.request("desktop_activate")
        try await f.guest.reply(
            appReq,
            focusReplyPayload(focusID: try XCTUnwrap(appReq["focus_id"]?.string), target: "app", instance: instance)
        )
        try await eventually { rt.desktopAppProjection.focus == .app(instance: instance) }

        // Late stale reply after switching back to .application
        model.setTab(.browser)
        let staleReq = try await f.guest.request("desktop_activate")
        model.setTab(.application, focusGuest: false)
        try await f.guest.reply(
            staleReq,
            focusReplyPayload(focusID: try XCTUnwrap(staleReq["focus_id"]?.string), target: "browser")
        )
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(rt.desktopAppProjection.focus, .app(instance: instance))
        XCTAssertEqual(model.tab, .application)

        // Single total deadline stops spinning and surfaces fallback without 2x10s serial wait
        model.desktopCoordinator.focusSwitchTimeout = .milliseconds(150)
        model.desktopCoordinator.focusSwitchRetryDelay = .milliseconds(40)
        let started = ContinuousClock.now
        model.setTab(.browser)
        _ = try await f.guest.request("desktop_activate")
        try await eventually(timeout: .seconds(2)) {
            model.desktopCoordinator.hasBrowserFocusSwitchFailure(for: rt)
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
        XCTAssertEqual(rt.desktopAppProjection.focus, .app(instance: instance))

        let traffic = try await f.guest.drain()
        XCTAssertFalse(traffic.contains("desktop_activate"), "timeout must not trigger a second attempt: \(traffic)")
    }

    func testLegacyOnOAuthIgnoredWhileFocusSwitchRequestInFlight() async throws {
        let f = try DesktopFixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime
        let instance = DesktopGuest.newID()
        try await handshakeWithAppWindow(f, instance: instance)

        model.setTab(.application)
        let initReq = try await f.guest.request("desktop_activate")
        try await f.guest.reply(
            initReq,
            focusReplyPayload(focusID: try XCTUnwrap(initReq["focus_id"]?.string), target: "app", instance: instance)
        )
        try await eventually { rt.desktopAppProjection.focus == .app(instance: instance) }

        // Part A: user switches to .browser; while desktopFocusRequest is in flight, legacy onOAuth(.appActivated)
        // must neither cancel the in-flight request nor yank the tab back to .application.
        model.setTab(.browser)
        let browserReq = try await f.guest.request("desktop_activate")
        XCTAssertEqual(browserReq["target"]?.string, "browser")

        rt.desktopApps.onOAuth?(.appActivated)
        XCTAssertEqual(model.tab, .browser, "legacy onOAuth must not yank tab while focus request is in flight")
        XCTAssertFalse(model.clipboardPaused.contains(rt.id), "ignored legacy onOAuth must not pause clipboard")

        // The original in-flight request must remain uncancelled and complete normally.
        try await f.guest.reply(
            browserReq,
            focusReplyPayload(focusID: try XCTUnwrap(browserReq["focus_id"]?.string), target: "browser")
        )
        try await eventually { rt.desktopAppProjection.focus == .browser }
        XCTAssertEqual(model.tab, .browser)
        XCTAssertFalse(model.desktopCoordinator.hasBrowserFocusSwitchFailure(for: rt))

        // Part B: reverse direction — user switches to .application; legacy onOAuth(.browserOpened)
        // arriving mid-flight must neither cancel the request nor yank the tab back to .browser.
        model.setTab(.application)
        let appReq = try await f.guest.request("desktop_activate")
        XCTAssertEqual(appReq["target"]?.string, "app")

        rt.desktopApps.onOAuth?(.browserOpened)
        XCTAssertEqual(model.tab, .application, "legacy onOAuth must not yank tab back to browser mid-flight")
        XCTAssertFalse(model.clipboardPaused.contains(rt.id))

        try await f.guest.reply(
            appReq,
            focusReplyPayload(focusID: try XCTUnwrap(appReq["focus_id"]?.string), target: "app", instance: instance)
        )
        try await eventually { rt.desktopAppProjection.focus == .app(instance: instance) }
        XCTAssertEqual(model.tab, .application)

        // Part C: even a late event after the reply must not reverse the user's selection.
        try await eventually { !model.desktopCoordinator.hasActiveFocusRequest }
        model.hostHooks.isAppActive = { true }
        model.hostHooks.isMainWindowKey = { true }
        rt.desktopApps.onOAuth?(.browserOpened)
        XCTAssertEqual(model.tab, .application)
        model.noteUserGesture(rt)
        rt.desktopApps.onOAuth?(.browserOpened)
        XCTAssertEqual(model.tab, .browser)
        XCTAssertTrue(model.clipboardPaused.contains(rt.id))
    }

    func testRootViewRemovesTabSwitchWithAnimation() throws {
        let kit = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit")
            .standardizedFileURL
        let rootSource = try String(contentsOf: kit.appendingPathComponent("UI/RootView.swift"), encoding: .utf8)
        XCTAssertFalse(rootSource.contains("withAnimation(.spring(response: 0.24, dampingFraction: 0.85))"),
                       "RootView must not animate content-area tab switches")
    }

    private final class OfflineURLProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }

    func testExplicitDesktopLaunchSupersedesEarlierTabChoiceWithoutGuestInput() async throws {
        let f = try DesktopFixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.clipboardOAuthCoordinator.hostPasteboard = { board }
        let catalog = model.store.desktopCatalog
        catalog.openRefreshTimeout = .milliseconds(50)
        catalog.artifacts = DesktopArtifactStore(paths: rt.paths, https: PluginHTTPS(testProtocol: OfflineURLProtocol.self))
        catalog.reload()
        let instance = DesktopGuest.newID()
        rt.wireGuestReady(for: try XCTUnwrap(rt.readyVM))
        f.ping(capabilities: desktopCapabilities + [DesktopGuest.oauthCapability], build: nil)
        let hello = try await f.guest.request("desktop_hello")
        try await f.guest.reply(hello, ["events": ["desktop_focus", "desktop_oauth"]])
        let status = try await f.guest.request("desktop_status")
        try await f.guest.reply(status, f.guest.snapshot(installed: true, window: instance))
        _ = try await f.guest.request("desktop_policy")
        try await eventually { rt.desktopApps.hasControl && rt.desktopAppProjection.installed?.hasWindow == true }
        model.hostHooks.isAppActive = { true }
        model.hostHooks.isMainWindowKey = { true }
        model.setTab(.application, focusGuest: false)
        model.requestDesktopOpen(rt)
        let refresh = try await f.guest.request("desktop_status")
        try await f.guest.reply(refresh, f.guest.snapshot(installed: true, window: instance))
        let activate = try await f.guest.request("desktop_activate")
        try await f.guest.reply(activate, focusReplyPayload(focusID: try XCTUnwrap(activate["focus_id"]?.string),
                                                         target: "app", instance: instance))
        try await eventually { model.desktopActions[ObjectIdentifier(rt)] == nil }

        func receive(_ event: String, _ payload: [String: Any]) throws {
            var body = payload
            body["event"] = event
            body["guestd_boot_id"] = try XCTUnwrap(hello["guestd_boot_id"]?.string)
            body["client_session_id"] = try XCTUnwrap(hello["client_session_id"]?.string)
            body["session_generation"] = 1
            rt.guest.handle(try JSONSerialization.data(withJSONObject: body))
        }
        try receive("desktop_oauth", ["app_id": DesktopGuest.appID, "instance_id": DesktopGuest.newID(), "stage": "browser_opened"])
        XCTAssertEqual(model.tab, .application, "A different instance has no navigation authority")
        try receive("desktop_oauth", ["app_id": DesktopGuest.appID, "instance_id": instance, "stage": "browser_opened"])
        XCTAssertEqual(model.tab, .browser)
        try receive("desktop_oauth", ["app_id": DesktopGuest.appID, "instance_id": instance, "stage": "app_activated"])
        XCTAssertEqual(model.tab, .application)
        try receive("desktop_focus", ["focus": ["target": "browser"]])
        XCTAssertEqual(rt.desktopAppProjection.focus, .browser)
        XCTAssertEqual(model.tab, .browser)
        XCTAssertTrue(model.clipboardPaused.contains(rt.id))

        model.setTab(.application, focusGuest: false)
        model.noteUserGesture(rt)
        model.hostHooks.isMainWindowKey = { false }
        try receive("desktop_focus", ["focus": ["target": "browser"]])
        XCTAssertEqual(model.tab, .application)
        XCTAssertFalse(GuestDisplayHostCoordinator.isDisplayBranchActive(for: rt, tab: .application))
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.open, .current, "The user can explicitly reopen the app")
    }

    private func runOpenDesktopAutoSwitchCase(isAppActive: Bool, isMainWindowKey: Bool,
                                              expectPaused: Bool, message: String,
                                              file: StaticString = #filePath, line: UInt = #line) async throws {
        let f = try DesktopFixture(installed: true, withModel: true)
        defer { f.close() }
        let model = try XCTUnwrap(f.model), rt = f.runtime
        let catalog = model.store.desktopCatalog
        catalog.openRefreshTimeout = .milliseconds(50)
        catalog.artifacts = DesktopArtifactStore(
            paths: rt.paths,
            https: PluginHTTPS(testProtocol: OfflineURLProtocol.self)
        )
        catalog.reload()

        let instance = DesktopGuest.newID()
        try await handshakeWithAppWindow(f, instance: instance)
        model.hostHooks.isAppActive = { isAppActive }
        model.hostHooks.isMainWindowKey = { isMainWindowKey }
        model.tab = .overview

        model.openDesktop(rt, replacing: nil)
        let statusReq = try await f.guest.request("desktop_status")
        try await f.guest.reply(statusReq, f.guest.snapshot(installed: true, window: instance))
        let req = try await f.guest.request("desktop_activate")
        try await f.guest.reply(
            req,
            focusReplyPayload(focusID: try XCTUnwrap(req["focus_id"]?.string), target: "app", instance: instance)
        )
        try await eventually { model.tab == .application && model.desktopActions[ObjectIdentifier(rt)] == nil }
        XCTAssertEqual(model.clipboardPaused.contains(rt.id), expectPaused, message, file: file, line: line)
    }

    /// Issue #534: completing `openDesktop` auto-switches to `.application`. Only pause host→guest
    /// clipboard when the app is inactive or the main window is not key; staying in the active key
    /// window keeps clipboard seamless.
    func testOpenDesktopAutoSwitchClipboardPauseFollowsActiveKeyWindow() async throws {
        // Case 1: App active AND main window is key → do NOT pause clipboard.
        try await runOpenDesktopAutoSwitchCase(
            isAppActive: true,
            isMainWindowKey: true,
            expectPaused: false,
            message: "openDesktop finishing while app is active and main window is key must not pause clipboard"
        )
        // Case 2: App inactive (even if main window reports key) → MUST pause clipboard.
        try await runOpenDesktopAutoSwitchCase(
            isAppActive: false,
            isMainWindowKey: true,
            expectPaused: true,
            message: "openDesktop finishing while app is inactive must pause clipboard"
        )
        // Case 3: App active, main window NOT key → MUST pause clipboard.
        try await runOpenDesktopAutoSwitchCase(
            isAppActive: true,
            isMainWindowKey: false,
            expectPaused: true,
            message: "openDesktop finishing while main window is not key must pause clipboard"
        )
    }
}

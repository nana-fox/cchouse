import AppKit
import CCHCore
import CryptoKit
import Darwin
import SwiftUI
import XCTest
@testable import CCHouseKit

/// Issue #593: the real root view and settings sheet in real windows, ordered behind everything and fully transparent.
@MainActor
final class WindowChromeLayoutTests: XCTestCase {
    private var root: URL!
    private var model: AppModel!

    override func setUp() async throws {
        // AppKit stops the sidebar and rubber band animations while the display sleeps.
        try XCTSkipIf(CGDisplayIsAsleep(CGMainDisplayID()) != 0, "needs a display that is awake")
        _ = NSApplication.shared
        root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cchwc-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let media = Data("fixture".utf8)
        let hash = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        try media.write(to: paths.baseDisk)
        try media.write(to: paths.baseEFI)
        try BaseManifest(version: "13.20261204.1", diskID: hash, diskSHA256: hash, diskSize: UInt64(media.count),
                         efiSHA256: hash).encoded().write(to: paths.baseManifest)
        var account = AccountConfig(id: AccountID("audit")!, displayName: "示例环境", macAddress: "02:11:22:33:44:55",
                                    cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        // Enough rows to scroll at 1180 × 760.
        account.sharedFolders = (0..<12).map {
            .init(id: "f\($0)", hostPath: root.path + "/project-\($0)", guestMount: "/home/claude/share/project-\($0)")
        }
        try store.save(account)
        model = try AppModel(paths: paths, secrets: nil)
        model.store.availableBytes = { _ in 1 << 40 }
        model.refreshHostDiskSpace()
    }

    override func tearDown() async throws {
        model?.shutdownControl()
        model = nil
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// The title-bar safe area is absent when a banner is rendered on its own.
    func testWorkspaceBannerStopsBelowTitleBar() throws {
        let rt = try XCTUnwrap(model.selected)
        rt.config.network = .fixedNode
        rt.config.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                                keychainRef: AccountConfig.keychainRef(for: rt.id))
        rt.applyUIPreviewState(mode: .fixedNode, claude: nil)
        for dark in [false, true] {
            let window = mainWindow(CGSize(width: 940, height: 600), dark: dark)
            defer { window.close() }
            let content = try XCTUnwrap(window.contentView)
            for collapsed in [false, true] {
                if collapsed { try collapseSidebar(in: content) }
                let top = content.bounds.height - window.contentLayoutRect.height
                XCTAssertGreaterThan(top, 0)
                var rowTop = top
                // Without the toolbar bridge, the collapsed environment control occupies a separate row.
                if #unavailable(macOS 15), collapsed { rowTop += 38 }
                // Sample the empty right margin, clear of text, buttons and the scroller.
                func sample(disconnected: Bool) throws -> (title: NSColor, row: NSColor) {
                    rt.netConnected = !disconnected
                    settle(0.2)
                    let rep = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                    content.cacheDisplay(in: content.bounds, to: rep)
                    let scale = CGFloat(rep.pixelsHigh) / content.bounds.height
                    func pixel(_ y: CGFloat) throws -> NSColor {
                        try XCTUnwrap(rep.colorAt(x: rep.pixelsWide - Int(32 * scale), y: Int(y * scale)))
                    }
                    return try (pixel(top / 2), pixel(rowTop + 5))
                }
                var canvasTitle: NSColor?
                for tab in [AppModel.Tab.overview, .browser, .terminal] {
                    model.tab = tab
                    settle(0.2)
                    let normal = try sample(disconnected: false)
                    let blocked = try sample(disconnected: true)
                    if tab == .overview {
                        canvasTitle = normal.title
                        XCTAssertNil(WorkspaceBanner.pick(for: rt, networkInCard: true))
                        XCTAssertEqual(normal.row, blocked.row, "Network state belongs in the card")
                    } else {
                        XCTAssertEqual(WorkspaceBanner.pick(for: rt), .disconnect)
                        XCTAssertNotEqual(normal.row, blocked.row, "Banner must actually render")
                    }
                    // The expanded browser normally draws the guest under the title bar.
                    // A banner moves that surface down, revealing the plain window canvas.
                    let expectedTitle = tab == .browser && !collapsed ? try XCTUnwrap(canvasTitle) : normal.title
                    XCTAssertEqual(expectedTitle, blocked.title, "Banner tinted the title bar on \(tab)")
                }
                model.tab = .overview
                settle(0.2)
                let normal = try sample(disconnected: false)
                let message = FolderCheckError.changed(String(repeating: "示例项目", count: 20)).description
                rt.lastError = message
                let error = try sample(disconnected: false)
                XCTAssertEqual(WorkspaceBanner.pick(for: rt), .error(message))
                XCTAssertNotEqual(normal.row, error.row, "Error must actually render")
                XCTAssertEqual(error.row.redComponent, error.row.blueComponent, accuracy: 0.04,
                               "Long errors use a neutral background")
                XCTAssertEqual(normal.title, error.title, "Long error tinted the title bar")
                rt.lastError = nil
            }
        }
    }

    func testOnlyLongErrorsTakeTwoLinesBelowTitleBar() throws {
        let rt = try XCTUnwrap(model.selected)
        let long = FolderCheckError.changed(String(repeating: "示例项目", count: 20)).description
        for dark in [false, true] {
            let window = mainWindow(CGSize(width: 940, height: 600), dark: dark)
            defer { window.close() }
            let content = try XCTUnwrap(window.contentView)
            for collapsed in [false, true] {
                if collapsed { try collapseSidebar(in: content) }
                func availableHeight(_ error: String?) throws -> CGFloat {
                    rt.lastError = error
                    settle(0.2)
                    if let error { XCTAssertEqual(WorkspaceBanner.pick(for: rt), .error(error)) }
                    return try overviewScroll(in: content).frame.height
                }
                let normal = try availableHeight(nil)
                let short = try availableHeight("请重新授权")
                let wrapped = try availableHeight(long)
                XCTAssertLessThan(short, normal)
                XCTAssertLessThan(wrapped, short)
                XCTAssertEqual(try availableHeight("第一行\n第二行"), wrapped, accuracy: 1)
                XCTAssertEqual(try availableHeight("第一行\n第二行\n第三行"), wrapped, accuracy: 1)
                XCTAssertEqual(try availableHeight(nil), normal, accuracy: 1)
            }
        }
    }

    /// Unlike the workspace banners, this one is inset inside the full-height browser surface.
    func testDegradedBrowserBannerStopsBelowTitleBar() throws {
        let rt = try XCTUnwrap(model.selected)
        rt.config.network = .fixedNode
        rt.config.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                                keychainRef: AccountConfig.keychainRef(for: rt.id))
        rt.applyUIPreviewState(mode: .fixedNode, claude: nil)
        model.tab = .browser
        rt.networkDegraded = true
        XCTAssertTrue(BrowserView.showsDegradedBanner(for: rt, in: model))
        let window = mainWindow(CGSize(width: 940, height: 600), dark: false)
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let top = content.bounds.height - window.contentLayoutRect.height
        let rep = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: rep)
        let scale = CGFloat(rep.pixelsHigh) / content.bounds.height
        let x = rep.pixelsWide * 2 / 3
        let title = try XCTUnwrap(rep.colorAt(x: x, y: Int(top / 2 * scale)))
        let row = try XCTUnwrap(rep.colorAt(x: x, y: Int((top + 5) * scale)))
        XCTAssertEqual(row.redComponent, row.blueComponent, accuracy: 0.04, "Neutral surface below toolbar")
        XCTAssertNotEqual(row, title)
        XCTAssertLessThanOrEqual(title.redComponent, title.blueComponent, "Warning overlaps the title bar")
    }

    func testCollapsedOverviewNeverDrawsUnderTheWindowControls() throws {
        for dark in [false, true] {
            for size in [CGSize(width: 940, height: 600), CGSize(width: 1180, height: 760)] {
                let label = "\(Int(size.width)) \(dark ? "dark" : "light")"
                let window = mainWindow(size, dark: dark)
                defer { window.close() }
                let content = try XCTUnwrap(window.contentView)
                let expanded = try overviewScroll(in: content)
                XCTAssertEqual(expanded.contentInsets.top, 0, "\(label): the expanded layout still uses the full height")
                XCTAssertEqual(expanded.convert(expanded.bounds, to: nil).maxY, content.bounds.maxY, accuracy: 0.5, label)

                try collapseSidebar(in: content)
                let scroll = try overviewScroll(in: content)
                let clip = scroll.contentView
                let bottom = try XCTUnwrap(scroll.documentView).frame.height - clip.bounds.height
                XCTAssertGreaterThan(bottom, 100, "\(label): fixture must scroll")
                for (position, y) in [("top", -scroll.contentInsets.top), ("middle", bottom / 2), ("bottom", bottom)] {
                    clip.scroll(to: CGPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(clip)
                    settle(0.1)
                    XCTAssertEqual(try titleBarColors(of: window).count, 1, "\(label), \(position): page content under the window controls")
                }
            }
        }
    }

    /// Collapsed, the environment menu moves next to the sidebar button. Expanded, the toolbar has no second entry.
    func testCollapsedToolbarShowsTheEnvironmentName() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("macOS 14 has no toolbar bridge") }
        let rt = model.runtimes[0]
        var widths: [CGFloat] = []
        for name in ["工作", String(repeating: "客户项目甲设计与交付环境", count: 5)] {
            rt.config.displayName = name
            for tab in [AppModel.Tab.overview, .browser, .terminal] {
                model.setTab(tab)
                let label = "\(name.count) \(tab)"
                let window = mainWindow(CGSize(width: 940, height: 600), dark: false)
                defer { window.close() }
                let content = try XCTUnwrap(window.contentView)
                XCTAssertNil(environmentEntry(in: window), "\(label): expanded")

                try collapseSidebar(in: content)
                let entry = try XCTUnwrap(environmentEntry(in: window), "\(label): collapsed")
                let frame = entry.convert(entry.bounds, to: nil)
                let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
                XCTAssertGreaterThan(frame.minX, zoom.convert(zoom.bounds, to: nil).maxX + 30, "\(label): right of the sidebar button")
                XCTAssertGreaterThanOrEqual(frame.minY, window.contentLayoutRect.maxY - 0.5, "\(label): inside the title bar")
                XCTAssertLessThan(frame.width, 260, "\(label): leaves room for the terminal toolbar")
                widths.append(frame.width)

                try collapseSidebar(in: content)
                XCTAssertNil(environmentEntry(in: window), "\(label): expanded again")
            }
        }
        XCTAssertGreaterThan(widths[3], widths[0] + 40, "a short name takes only the room it needs")
    }

    /// The pop-up is intercepted: no menu appears on screen and nothing tracks.
    func testCollapsedToolbarEntryOpensTheEnvironmentMenu() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("macOS 14 has no toolbar bridge") }
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApp.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApp.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
        var titles: [String] = []
        let popUp: @convention(block) (NSMenu, NSMenuItem?, NSPoint, NSView?) -> Bool = { menu, _, _, _ in
            titles = menu.items.map(\.title)
            return false
        }
        let method = try XCTUnwrap(class_getInstanceMethod(NSMenu.self, #selector(NSMenu.popUp(positioning:at:in:))))
        let original = method_setImplementation(method, imp_implementationWithBlock(popUp))
        defer { method_setImplementation(method, original) }

        let window = mainWindow(CGSize(width: 940, height: 600), dark: false)
        defer { window.close() }
        try collapseSidebar(in: try XCTUnwrap(window.contentView))
        let button = try XCTUnwrap(toolbarElement("toolbar.environment", in: window))
        XCTAssertEqual(button.accessibilityLabel?(), "环境菜单，示例环境，离线 · 已关机")
        _ = button.accessibilityPerformPress?()
        settle(0.3)
        XCTAssertTrue(titles.contains("管理环境"), "\(titles)")
    }

    /// One switch beside the name, in the sidebar or in the collapsed title bar.
    func testPowerSwitchFollowsTheEnvironmentName() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("macOS 14 has no toolbar bridge") }
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApp.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApp.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
        let rt = model.runtimes[0]
        let window = mainWindow(CGSize(width: 940, height: 600), dark: false)
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let sidebar = try XCTUnwrap(element("environment.power", in: [content]))
        XCTAssertNil(toolbarElement("environment.power", in: window))
        XCTAssertEqual(sidebar.accessibilityLabel?(), "环境开关，示例环境")

        try collapseSidebar(in: content)
        let button = try XCTUnwrap(toolbarElement("environment.power", in: window))
        XCTAssertEqual(button.accessibilityLabel?(), "环境开关，示例环境")
        XCTAssertEqual(toolbarElement("toolbar.environment", in: window)?.accessibilityLabel?(), "环境菜单，示例环境，离线 · 已关机")
        let permit = try XCTUnwrap(rt.beginPluginEdit("fixture"))
        _ = button.accessibilityPerformPress?()
        settle(0.2)
        XCTAssertEqual(model.toast?.message, AccountTxn.Kind.configurePlugin.status, "reaches the shared power action")
        rt.finishPluginEdit(permit)
    }

    /// The longest name, folder and status together must not push anything into the overflow menu.
    func testCollapsedTerminalToolbarFitsTheMinimumWindow() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("macOS 14 has no toolbar bridge") }
        let rt = model.runtimes[0]
        rt.config.displayName = String(repeating: "客户项目甲设计与交付环境", count: 5)
        let vm = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: vm, desktopReady: true)
        defer { rt.teardown(error: nil) }
        for _ in 0..<12 { rt.externalSessionOpened() }
        var sockets: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets), 0)
        let (ours, peer) = (sockets[0], sockets[1])
        defer { Darwin.close(peer) }
        rt.terminal.adopt(fd: ours, owner: nil, release: { Darwin.close(ours) }, cwd: nil, launch: .claude)
        rt.terminal.cwd = "/home/claude/share/" + String(repeating: "deeply-nested-project/", count: 6)
        let failure = PTYFrame(.error, Data("{\"message\":\"PTY process could not start on this guest\"}".utf8)).encoded()
        XCTAssertEqual(failure.withUnsafeBytes { write(peer, $0.baseAddress!, failure.count) }, failure.count)
        settle(0.3)
        XCTAssertNotNil(rt.terminal.ended, "fixture: the status shows 新开终端")
        model.setTab(.terminal)
        let window = mainWindow(CGSize(width: 940, height: 600), dark: false)
        defer { window.close() }
        try collapseSidebar(in: try XCTUnwrap(window.contentView))
        let toolbar = try XCTUnwrap(window.toolbar)
        XCTAssertNotNil(environmentEntry(in: window))
        // Spaces and the split view separator have no view and never count as visible.
        let controls = toolbar.items.filter { $0.view != nil }
        XCTAssertGreaterThanOrEqual(controls.count, 4)
        let visible = toolbar.visibleItems ?? []
        XCTAssertEqual(controls.filter { !visible.contains($0) }.map(\.itemIdentifier.rawValue), [], "nothing overflows")
        let frames = controls.compactMap(\.view).map { $0.convert($0.bounds, to: nil) }
        XCTAssertLessThanOrEqual(try XCTUnwrap(frames.map(\.maxX).max()), 940, "\(frames)")
        XCTAssertEqual(rt.terminal.cwd?.hasPrefix("/home/claude/share/deeply"), true, "fixture: the long folder is still shown")
    }

    /// The page is shorter than the window: only the rubber band of a real scroll gesture moves it.
    func testCollapsedServicePageNeverDrawsUnderTheWindowControls() throws {
        let rt = model.runtimes[0]
        let entry = try DesktopUXPreview.service()
        var library = PluginLibrary()
        library.plugins = [entry]
        model.store.pluginLibrary = library
        var settings = AccountPluginSettings()
        settings.plugins[entry.id] = .init(enabled: true)
        try settings.write(rt.id, in: model.store.paths)
        rt.plugins.refreshListeners()
        for dark in [false, true] {
            for size in [CGSize(width: 940, height: 600), CGSize(width: 1180, height: 760)] {
                let label = "\(Int(size.width)) \(dark ? "dark" : "light")"
                model.serviceID = nil
                let window = mainWindow(size, dark: dark)
                defer { window.close() }
                let content = try XCTUnwrap(window.contentView)
                try collapseSidebar(in: content)
                let overview = try overviewScroll(in: content)
                model.serviceID = entry.id
                // The page switch has no fixed duration. Until it lands, the scroll view found here is the overview's,
                // which then leaves the window and never moves.
                let deadline = Date().addingTimeInterval(5)
                while try overviewScroll(in: content) === overview, Date() < deadline { settle(0.01) }
                settle(0.3)
                let scroll = try overviewScroll(in: content)
                XCTAssertFalse(scroll === overview, "\(label): the service page must replace the overview")
                XCTAssertEqual(try titleBarColors(of: window).count, 1, "\(label), at rest")
                try wheel(scroll, phase: .began, -10)
                for _ in 0..<30 { try wheel(scroll, phase: .changed, -40); settle(0.01) }
                XCTAssertGreaterThan(scroll.contentView.bounds.minY, 40, "\(label): fixture must reach the title bar")
                XCTAssertEqual(try titleBarColors(of: window).count, 1, "\(label): page content under the window controls")
                try wheel(scroll, phase: .ended, 0)
            }
        }
    }

    /// Reopening during a service update can hide the empty application group while its
    /// index loads, then restore the group before the window has drawn a smaller frame.
    func testSheetReturnsToOriginalHeightDuringShrink() throws {
        let parent = hiddenWindow(CGSize(width: 940, height: 600))
        let size = CGSize(width: SheetLayout.standardWidth, height: 360)
        let sheet = hiddenWindow(size)
        let sizer = SheetWindowSizer.SheetSizerView()
        sizer.targetHeight = size.height
        sheet.contentView = sizer
        parent.orderBack(nil)
        parent.beginSheet(sheet)
        defer { parent.endSheet(sheet); sheet.close(); parent.close() }
        settle(0.5)

        sizer.targetHeight = size.height - 80
        // Queue the second measurement after the first apply(), but before its animation advances.
        DispatchQueue.main.async { sizer.targetHeight = size.height }
        settle(0.6)
        XCTAssertEqual(sheet.frame.height, size.height, accuracy: 1)
        XCTAssertEqual(sheet.contentMinSize.height, size.height, accuracy: 1)
        XCTAssertEqual(sheet.contentMaxSize.height, size.height, accuracy: 1)
    }

    func testPreferencesStayInsideTheMinimumWindow() throws {
        let parent = hiddenWindow(CGSize(width: 940, height: 600))
        let host = NSHostingView(rootView: PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache,
                                                            previewCLIStatus: .notInstalled).environmentObject(model))
        settle(0.1)
        host.layoutSubtreeIfNeeded()
        let natural = host.fittingSize.height
        XCTAssertGreaterThan(natural, 600, "fixture: taller than the minimum window")
        let sheet = hiddenWindow(host.fittingSize)
        sheet.contentView = host
        parent.orderBack(nil)
        parent.beginSheet(sheet)
        defer { parent.endSheet(sheet); sheet.close(); parent.close() }
        settle(0.6)

        XCTAssertEqual(sheet.frame.height, 600 - SheetLayout.parentMargin, accuracy: 1)
        XCTAssertLessThanOrEqual(host.fittingSize.height, sheet.frame.height + 0.5, "the footer is not pushed out")
        let scroll = try XCTUnwrap(descendants(of: host).lazy.compactMap { $0 as? NSScrollView }.first)
        XCTAssertEqual(try XCTUnwrap(scroll.documentView).frame.height - scroll.contentView.bounds.height,
                       natural - sheet.frame.height, accuracy: 1, "exactly the hidden part scrolls")

        parent.setContentSize(CGSize(width: 1180, height: 760))
        settle(0.6)
        XCTAssertEqual(sheet.frame.height, natural, accuracy: 1, "a taller window shows the whole sheet again")
    }

    /// The same chrome as `AppDelegate.buildWindow`.
    private func mainWindow(_ size: CGSize, dark: Bool) -> NSWindow {
        let window = hiddenWindow(size, style: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.toolbarStyle = .unifiedCompact
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        let hosting = NSHostingController(rootView: RootView().environmentObject(model))
        if #available(macOS 15.0, *) { hosting.sceneBridgingOptions = [.toolbars, .title] }
        window.contentViewController = hosting
        window.setFrame(CGRect(origin: .zero, size: size), display: true)
        window.orderBack(nil)
        settle(0.5)
        return window
    }

    private func environmentEntry(in window: NSWindow) -> NSView? {
        (window.toolbar?.items ?? []).compactMap(\.view).flatMap(descendants)
            .first { $0.identifier == MoreMenu.toolbarAnchorID }
    }

    private func toolbarElement(_ identifier: String, in window: NSWindow) -> AnyObject? {
        element(identifier, in: (window.toolbar?.items ?? []).compactMap(\.view))
    }

    private func element(_ identifier: String, in roots: [NSView]) -> AnyObject? {
        func find(_ node: AnyObject, _ depth: Int) -> AnyObject? {
            if node.accessibilityIdentifier?() == identifier { return node }
            guard depth < 40 else { return nil }
            return (node.accessibilityChildren?() ?? []).lazy.compactMap { find($0 as AnyObject, depth + 1) }.first
        }
        return roots.lazy.compactMap { find($0, 0) }.first
    }

    /// Toggles: a second call expands it again.
    private func collapseSidebar(in content: NSView) throws {
        let split = try XCTUnwrap(descendants(of: content).lazy.compactMap { $0 as? NSSplitView }.first)
        try XCTUnwrap(split.delegate as? NSSplitViewController).toggleSidebar(nil)
        settle(0.8)
    }

    /// One trackpad event, delivered to the view directly.
    private func wheel(_ scroll: NSScrollView, phase: CGScrollPhase, _ deltaY: Int32) throws {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: deltaY, wheel2: 0, wheel3: 0))
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
    }

    private func hiddenWindow(_ size: CGSize, style: NSWindow.StyleMask = .borderless) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        return window
    }

    private func settle(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func descendants(of view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func overviewScroll(in content: NSView) throws -> NSScrollView {
        try XCTUnwrap(descendants(of: content).lazy.compactMap { $0 as? NSScrollView }.first { $0.frame.width > 500 })
    }

    /// Distinct colors the page draws in the title bar strip. The window controls live outside the content view.
    private func titleBarColors(of window: NSWindow) throws -> Set<[Int]> {
        let content = try XCTUnwrap(window.contentView)
        let rep = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: rep)
        let scale = CGFloat(rep.pixelsHigh) / content.bounds.height
        let height = Int((content.bounds.height - window.contentLayoutRect.height) * scale)
        XCTAssertGreaterThan(height, 20)
        var colors: Set<[Int]> = []
        for y in stride(from: 0, to: height, by: 2) {
            // The scroller at the right edge is not page content.
            for x in stride(from: 0, to: rep.pixelsWide - Int(24 * scale), by: 3) {
                let color = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                colors.insert([color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) })
            }
        }
        return colors
    }
}

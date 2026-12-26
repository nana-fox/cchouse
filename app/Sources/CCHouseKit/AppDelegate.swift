import AppKit
import CCHCore
import Combine
import SwiftUI

/// Single window + main menu + menu bar extra. Closing the window keeps the app (and VMs) alive.
@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation {
    static weak var shared: AppDelegate?

    private(set) var model: AppModel!
    private(set) var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var statusMenu = NSMenu()
    private var workspaceMenu: NSMenu?
    private var cancellables: Set<AnyCancellable> = []
    private var quitting = false
    private var quitDrained = false
    private var appKitQuitPending = false
    private var signals: TerminationSignals?
    private let quitWatchdogQueue = DispatchQueue(label: "cchouse.quit-watchdog")
    private var quitWatchdog: DispatchWorkItem?
    #if DEBUG
    var quitWatchdogGraceForTesting: TimeInterval?
    var onForceQuitForTesting: (@Sendable () -> Void)?
    #endif
    private var quitHUD: NSPanel?
    private let updater: any AppUpdating
    private var relaunchCoordinator: AppUpdateRelaunchCoordinator?
    private let exportDiagnosticsAction: (AppModel) -> Void

    /// `cch` started the app in the background (`open -g --env CCH_LAUNCHED_BY_CLI=1`): it must not take
    /// focus from the user's terminal. The window appears on Dock click / menu bar / OAuth as usual.
    nonisolated static let launchedByCLIKey = "CCH_LAUNCHED_BY_CLI"
    nonisolated static func showsWindowAtLaunch(environment: [String: String]) -> Bool {
        environment[launchedByCLIKey] != "1"
    }

    /// Automated live audits (`scripts/ux-live-audit.sh`) run an isolated `CCHOUSE_HOME` with `CCH_BACKGROUND=1`:
    /// an accessory app whose window is ordered in behind everything, so captures never take the user's focus.
    nonisolated static let backgroundKey = "CCH_BACKGROUND"
    nonisolated static func isBackgroundAutomation(environment: [String: String]) -> Bool {
        environment[backgroundKey] == "1" && !(environment["CCHOUSE_HOME"] ?? "").isEmpty
    }
    nonisolated static let runsInBackground = isBackgroundAutomation(environment: ProcessInfo.processInfo.environment)
    private func activateUnlessBackground() {
        if !Self.runsInBackground { NSApp.activate(ignoringOtherApps: true) }
    }
    private func activateOtherInstance() {
        guard !Self.runsInBackground else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "com.cchouse.app")
            .first { $0.processIdentifier != me }?.activate()
    }

    /// `app/scripts/build-app.sh --dev` (scripts/dev-run.sh) renames the bundle; only the Dock badge and
    /// the menu bar title tell it apart from the release.
    nonisolated static func isDevBuild(bundleID: String? = Bundle.main.bundleIdentifier) -> Bool {
        bundleID == DevBuild.bundleID
    }
    #if DEBUG
    nonisolated static func previewMenu(environment: [String: String]) -> String? {
        guard !isBackgroundAutomation(environment: environment) else { return nil }
        return environment["CCH_PREVIEW_MENU"]
    }

    static func uiPreviewRefusal(root: URL, environment: [String: String], devBuild: Bool = isDevBuild()) -> String? {
        guard environment["CCH_UI_PREVIEW"] == "1" else { return nil }
        guard !AppModel.isSafeUIPreviewRoot(root, environment: environment, devBuild: devBuild) else { return nil }
        return "CCH_UI_PREVIEW=1 仅允许在带 \(AppModel.uiPreviewMarkerName) 标记的干净临时目录中运行（拒绝访问 \(root.path)）"
    }
    #endif
    nonisolated static func statusTitle(_ text: String, dev: Bool) -> String { dev ? "DEV " + text : text }

    public override convenience init() {
        self.init(updater: DisabledAppUpdater())
    }

    public init(updater: any AppUpdating) {
        self.updater = updater
        exportDiagnosticsAction = { $0.exportDiagnostics() }
        super.init()
        AppDelegate.shared = self
    }

    init(model: AppModel, exportDiagnosticsAction: @escaping (AppModel) -> Void) {
        self.model = model
        self.updater = model.updater
        self.exportDiagnosticsAction = exportDiagnosticsAction
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Avoid abrupt process termination if a peer closes a vsock/socket right between readiness and write.
        signal(SIGPIPE, SIG_IGN)
        // Old cchouse-cli data (or any unmarked, non-empty root) is never read or written: refuse to start.
        let paths = CCHPaths.resolve()
        #if DEBUG
        if let previewRefusal = Self.uiPreviewRefusal(root: paths.root, environment: ProcessInfo.processInfo.environment) {
            refuseDataRoot(paths, DevRootRefusal(description: previewRefusal))
            return
        }
        #endif
        if let refusal = CCHPaths.devRootRefusal() {
            refuseDataRoot(paths, DevRootRefusal(description: refusal))
            return
        }
        var archivedLegacyRoot: URL?
        do {
            try DataLayout.prepare(paths.root)
        } catch {
            guard let archived = handleDataRootRefusal(paths, error, allowArchive: true) else { return }
            archivedLegacyRoot = archived
        }
        // Single instance per CCHOUSE_HOME: a second copy would boot the same disk.raw twice.
        if ControlServer.isLive(paths.controlSocket.path) {
            activateOtherInstance()
            NSApp.terminate(nil)
            return
        }
        // The model re-checks the root itself (it may have changed since); a refusal there is fatal too.
        do {
            model = try AppModel(paths: paths)
        } catch is InstanceLock.Busy {
            // Another cchouse owns this data root (raced past the control.sock check): hand over, touch nothing.
            activateOtherInstance()
            NSApp.terminate(nil)
            return
        } catch {
            refuseDataRoot(paths, error)
            return
        }
        model.hostHooks = .bridging(self)
        model.attachUpdater(updater)
        installTerminationSignals()
        launchUI(for: model, environment: ProcessInfo.processInfo.environment)
        if let archivedLegacyRoot {
            model.showToast("已将旧数据保留至「\(archivedLegacyRoot.lastPathComponent)」", duration: 6)
        }
        startUpdater(for: model)
        unsetenv(Self.launchedByCLIKey) // not passed on to Xray / helper children
    }

    func launchUI(for model: AppModel, environment: [String: String]) {
        self.model = model
        model.startAppearanceSync(NSApp)
        NSApp.mainMenu = buildMainMenu()
        if Self.isDevBuild() { NSApp.dockTile.badgeLabel = "DEV" }
        buildWindow()
        buildStatusItem()
        model.anyChange
            .throttle(for: .milliseconds(200), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] in self?.refreshStatusItem() }
            .store(in: &cancellables)
        refreshStatusItem()
        if Self.showsWindowAtLaunch(environment: environment) { showMainWindow() }
    }

    private func startUpdater(for model: AppModel) {
        let coordinator = AppUpdateRelaunchCoordinator(
            activitySnapshot: { [weak model] in model?.updateActivitySnapshot() ?? AppUpdateActivitySnapshot() },
            prepareForTermination: { [weak self] in self?.prepareForTermination() },
            confirmShutdown: { [weak self] runningCount, completion in
                self?.confirmShutdownForUpdate(runningCount: runningCount, completion: completion)
            },
            showNotice: { [weak model] message in model?.showToast(message, duration: 5) },
            isAppActive: { NSApp.isActive },
            observeActivityChanges: { [weak model] handler in
                model?.observeUpdateActivityChanges(handler) ?? AnyCancellable {}
            }
        )
        relaunchCoordinator = coordinator
        let host = AppUpdaterHost(
            isAppActive: { NSApp.isActive },
            hasVisibleWindow: { [weak self] in self?.window?.isVisible == true },
            hasBlockingModal: { [weak self, weak model] in
                model?.sheet != nil || model?.dialog != nil || self?.window?.attachedSheet != nil
            },
            activateIfAllowed: { [weak self] in self?.activateUnlessBackground() },
            showNotice: { [weak model] message in model?.showToast(message, duration: 5) },
            relaunchCoordinator: coordinator
        )
        updater.startIfEligible(host: host)
    }

    enum ShutdownConfirmationPresentation: Equatable {
        case sheetModal(NSWindow)
        case runLoopModal
    }

    static func shutdownConfirmationPresentation(for window: NSWindow?) -> ShutdownConfirmationPresentation {
        if let window, window.isVisible, window.attachedSheet == nil {
            return .sheetModal(window)
        }
        return .runLoopModal
    }

    static func makeShutdownConfirmationAlert(runningCount: Int) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = AppUpdateRelaunchGate.shutdownConfirmationTitle()
        alert.informativeText = AppUpdateRelaunchGate.shutdownConfirmationMessage(runningCount: runningCount)
        alert.addButton(withTitle: "关闭并更新")
        alert.addButton(withTitle: "稍后")
        return alert
    }

    /// Presents the running-VM shutdown confirmation without ever calling `runModal()` on a
    /// GCD main-queue block (which would starve `DispatchQueue.main` / `@MainActor` tasks,
    /// `ControlServer`, and VM callbacks while accounts are live).
    static func presentShutdownConfirmation(
        runningCount: Int,
        windowProvider: @escaping @MainActor () -> NSWindow?,
        activate: @escaping @MainActor () -> Void,
        scheduleOnRunLoop: (@escaping @MainActor () -> Void) -> Void = { block in
            RunLoop.main.perform(inModes: [.default, .modalPanel]) {
                MainActor.assumeIsolated(block)
            }
        },
        beginSheet: @escaping @MainActor (NSAlert, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void = { alert, window, done in
            PanelPresenter.present(alert, over: window, completion: done)
        },
        runModal: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        scheduleOnRunLoop {
            activate()
            let alert = makeShutdownConfirmationAlert(runningCount: runningCount)
            switch shutdownConfirmationPresentation(for: windowProvider()) {
            case .sheetModal(let hostWindow):
                beginSheet(alert, hostWindow) { response in
                    completion(response == .alertFirstButtonReturn)
                }
            case .runLoopModal:
                let response = runModal(alert)
                completion(response == .alertFirstButtonReturn)
            }
        }
    }

    private func confirmShutdownForUpdate(runningCount: Int, completion: @escaping (Bool) -> Void) {
        Self.presentShutdownConfirmation(
            runningCount: runningCount,
            windowProvider: { [weak self] in self?.window },
            activate: { [weak self] in self?.activateUnlessBackground() },
            completion: completion
        )
    }

    private struct DevRootRefusal: Error, CustomStringConvertible { let description: String }

    enum DataRootRefusalAction: Equatable {
        case quit
        case revealInFinder
        case archiveAndContinue(version: String)
    }

    static func makeDataRootRefusalAlert(paths: CCHPaths, error: Error, allowArchive: Bool = true) -> (alert: NSAlert, archivableVersion: String?) {
        let alert = NSAlert()
        if allowArchive,
           case let DataLayout.Refusal.unsupportedVersion(root, version) = error,
           DataLayout.isArchivableLegacyVersion(version) {
            alert.alertStyle = .warning
            alert.messageText = "检测到早期版本的旧数据，与当前版本不兼容"
            alert.informativeText = "旧目录「\(root)」来自早期测试版本（布局版本 \(version)），新版环境无法直接沿用。点击「保留旧数据并全新开始」会将旧目录原样重命名保留在同级位置（绝不删除），并立即以全新数据目录启动。"
            alert.addButton(withTitle: "保留旧数据并全新开始")
            alert.addButton(withTitle: "在访达中显示")
            alert.addButton(withTitle: "退出").keyEquivalent = "\u{1b}"
            return (alert, version)
        }
        alert.alertStyle = .critical
        alert.messageText = "无法使用数据目录"
        if let refusal = error as? DataLayout.Refusal {
            alert.informativeText = refusal.description
        } else {
            alert.informativeText = "\(UserErrorFormatter.message(error))\n\n数据目录：\(paths.root.path)"
        }
        alert.addButton(withTitle: "退出")
        alert.addButton(withTitle: "在访达中显示")
        return (alert, nil)
    }

    static func dataRootRefusalAction(response: NSApplication.ModalResponse, archivableVersion: String?) -> DataRootRefusalAction {
        if let version = archivableVersion {
            switch response {
            case .alertFirstButtonReturn: return .archiveAndContinue(version: version)
            case .alertSecondButtonReturn: return .revealInFinder
            default: return .quit
            }
        }
        return response == .alertSecondButtonReturn ? .revealInFinder : .quit
    }

    static func makeArchiveFailureAlert(paths: CCHPaths, error: Error) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "无法归档旧数据目录"
        alert.informativeText = "\(UserErrorFormatter.message(error))\n\n原数据目录已保留未被删除：\(paths.root.path)"
        alert.addButton(withTitle: "退出")
        alert.addButton(withTitle: "在访达中显示")
        return alert
    }

    nonisolated static func shouldPresentDataRootRefusalModal(environment: [String: String]) -> Bool {
        !isBackgroundAutomation(environment: environment)
    }

    private func refuseDataRoot(_ paths: CCHPaths, _ error: Error) {
        _ = handleDataRootRefusal(paths, error, allowArchive: false)
    }

    @discardableResult
    func handleDataRootRefusal(
        _ paths: CCHPaths,
        _ error: Error,
        allowArchive: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        presentAlert: ((NSAlert) -> NSApplication.ModalResponse)? = nil,
        terminate: ((Int32) -> Void)? = nil
    ) -> URL? {
        NSLog("cchouse: refusing data root \(paths.root.path): \(error)")
        fflush(stderr)
        guard Self.shouldPresentDataRootRefusalModal(environment: environment) else {
            if let terminate {
                terminate(1)
            } else {
                exit(1)
            }
            return nil
        }
        activateUnlessBackground()
        let built = Self.makeDataRootRefusalAlert(paths: paths, error: error, allowArchive: allowArchive)
        let response = presentAlert?(built.alert) ?? built.alert.runModal()
        switch Self.dataRootRefusalAction(response: response, archivableVersion: built.archivableVersion) {
        case .archiveAndContinue(let version):
            do {
                let archived = try DataLayout.archiveLegacyRoot(paths.root, version: version)
                NSLog("cchouse: archived legacy layout-version \(version) root to \(archived.path)")
                return archived
            } catch {
                NSLog("cchouse: failed to archive legacy data root \(paths.root.path): \(error)")
                let failure = Self.makeArchiveFailureAlert(paths: paths, error: error)
                let failureResponse = presentAlert?(failure) ?? failure.runModal()
                if failureResponse == .alertSecondButtonReturn {
                    NSWorkspace.shared.activateFileViewerSelecting([paths.root])
                }
                if let terminate { terminate(1) } else { NSApp.terminate(nil) }
                return nil
            }
        case .revealInFinder:
            // Nothing is read or written here: revealing the folder only lets the user back it up / move it.
            NSWorkspace.shared.activateFileViewerSelecting([paths.root])
            if let terminate { terminate(0) } else { NSApp.terminate(nil) }
            return nil
        case .quit:
            if let terminate { terminate(0) } else { NSApp.terminate(nil) }
            return nil
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        cancelQuitWatchdog()
        model?.cancelAllNetworkProbes()
        model?.shutdownControl()
        XraySupervisor.killAllChildren()
    }

    /// `kill`, logout and launchd send SIGTERM; by default that kills the process with VMs mid-write.
    /// The first SIGTERM/SIGINT stops every account gracefully, then quits; a second signal, or the
    /// watchdog after `quitGrace` seconds, kills Xray and exits at once. Both run off the main thread,
    /// so a busy main thread can never keep the process (and its xray / VirtualMachine.xpc) alive.
    /// Budget: 12 s ACPI grace + 10 s hard-stop retry cap + 2 s shared network drain + 1 s margin = 25 s.
    nonisolated static let quitGrace: TimeInterval = AccountRuntime.gracefulStopGrace
        + AccountRuntime.hardStopRetrySeconds
        + AccountRuntime.quitNetworkDrainLimit
        + 1
    /// Off-main safety watchdog for ⌘Q (`applicationShouldTerminate`), aligned with `TerminationSignals`.
    nonisolated static let appQuitWatchdogGrace: TimeInterval = quitGrace

    private func armQuitWatchdog() {
        guard quitWatchdog == nil else { return }
        #if DEBUG
        let grace = quitWatchdogGraceForTesting ?? Self.appQuitWatchdogGrace
        let forceQuit = onForceQuitForTesting
        #else
        let grace = Self.appQuitWatchdogGrace
        let forceQuit: (@Sendable () -> Void)? = nil
        #endif
        let item = DispatchWorkItem {
            NSLog("cchouse: forced exit (graceful quit exceeded %.1f s)", grace)
            if let forceQuit {
                forceQuit()
            } else {
                TerminationSignals.forceExit()
            }
        }
        quitWatchdog = item
        quitWatchdogQueue.asyncAfter(deadline: .now() + grace, execute: item)
    }

    private func cancelQuitWatchdog() {
        quitWatchdog?.cancel()
        quitWatchdog = nil
    }

    private func installTerminationSignals() {
        let grace = Self.quitGrace
        let s = TerminationSignals(grace: grace, graceful: {
            DispatchQueue.main.async { MainActor.assumeIsolated { AppDelegate.shared?.quitFromSignal() } }
        }, force: {
            NSLog("cchouse: forced exit (second signal or graceful quit exceeded \(Int(grace)) s)")
            TerminationSignals.forceExit()
        })
        s.install()
        signals = s
    }

    /// Cancel, never confirm, before asking AppKit to terminate with a sheet attached.
    public func prepareForTermination() {
        model?.dialog = nil
        model?.sheet = nil
        Self.dismissAttachedSheets(on: window)
    }

    static func dismissAttachedSheets(on window: NSWindow?) {
        guard let window else { return }
        var chain: [(parent: NSWindow, sheet: NSWindow)] = []
        var parent = window
        while let sheet = parent.attachedSheet {
            chain.append((parent, sheet))
            parent = sheet
        }
        for pair in chain.reversed() {
            pair.parent.endSheet(pair.sheet, returnCode: .cancel)
        }
    }

    private var menuQuitRefusal: String? {
        guard let model else { return nil }
        var activity = model.updateActivitySnapshot()
        // stopAll cancels and drains silent background work, including waits for idle VMs.
        activity.baseSetupWorking = model.baseSetup.isWorking
        return Self.quitRefusal(activity, sheetLocked: model.sheetDismissDisabled, cliBusy: model.cliBusy)
    }

    static func quitRefusal(_ activity: AppUpdateActivitySnapshot, sheetLocked: Bool, cliBusy: Bool) -> String? {
        if case .deferUntilIdle(let reason) = AppUpdateRelaunchGate.evaluate(activity) {
            return "正在\(reason)，请稍后退出"
        }
        if sheetLocked || cliBusy { return "请等待当前操作完成后再退出" }
        return nil
    }

    @objc private func quitFromMenu() {
        // Stay on the menu event, outside a main-queue block: .terminateLater must drain it.
        requestMenuQuit { NSApp.terminate(nil) }
    }

    func requestMenuQuit(terminate: () -> Void) {
        guard !quitting, menuQuitRefusal == nil else { return }
        prepareForTermination()
        terminate()
    }

    /// Never `NSApp.terminate` with VMs running from here: this runs inside a main-queue block, and
    /// `.terminateLater` would spin AppKit's nested run loop *inside* that block — the serial main
    /// queue could then never drain again (stop timeouts, guestDidStop, the stopAll completion all
    /// starve), which is exactly the SIGTERM hang. Stop first; terminate once nothing is running.
    func quitFromSignal() {
        guard !quitting else { return }
        quitting = true
        guard let model else { NSApp.terminate(nil); return }
        model.stopAll { [self] in
            cancelQuitWatchdog()
            quitDrained = true
            if appKitQuitPending {
                NSApp.reply(toApplicationShouldTerminate: true)
                return
            }
            prepareForTermination()
            NSApp.terminate(nil)
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    /// Quit shuts every online account down gracefully first.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitDrained, let model else { return .terminateNow }
        if !quitting {
            quitting = true
            let running = model.runtimes.filter { $0.vmState != .stopped }.count
            if running > 0 { showQuitHUD(running: running) }
            model.stopAll { [self] in
                cancelQuitWatchdog()
                quitDrained = true
                if appKitQuitPending { NSApp.reply(toApplicationShouldTerminate: true) }
            }
        }
        // A second Quit never bypasses the drain. A synchronous drain need not start a nested loop.
        if quitDrained { return .terminateNow }
        armQuitWatchdog()
        appKitQuitPending = true
        return .terminateLater
    }

    /// ⌘Q with accounts running: shutting the VMs down cleanly takes a few seconds, so say so.
    private func showQuitHUD(running: Int) {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 64),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .floating
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.contentView = NSHostingView(rootView: QuitHUDView(text: "正在安全关闭 \(running) 个环境…"))
        if let w = window, w.isVisible {
            p.setFrameOrigin(NSPoint(x: w.frame.midX - 150, y: w.frame.midY - 32))
        } else {
            p.center()
        }
        p.orderFrontRegardless()
        quitHUD = p
    }

    // MARK: window

    private func buildWindow() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "cchouse"
        w.toolbarStyle = .unifiedCompact
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.titlebarSeparatorStyle = .none
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 940, height: 600)
        w.delegate = self
        let hosting = NSHostingController(rootView: RootView().environmentObject(model))
        if #available(macOS 15.0, *) {
            hosting.sceneBridgingOptions = [.toolbars, .title]
        }
        w.contentViewController = hosting
        if let frame = model.global.windowFrame { w.setFrame(from: frame) } else { w.center() }
        #if DEBUG
        if AppModel.isSafeUIPreviewRoot(model.store.paths.root, environment: ProcessInfo.processInfo.environment) {
            switch ProcessInfo.processInfo.environment["CCH_PREVIEW_APPEARANCE"] {
            case "dark": w.appearance = NSAppearance(named: .darkAqua)
            case "light": w.appearance = NSAppearance(named: .aqua)
            default: break
            }
            let width = ProcessInfo.processInfo.environment["CCH_PREVIEW_NARROW"] == "1" ? 940 : 1180
            w.setContentSize(NSSize(width: width, height: 760))
            w.center()
        } else {
            w.setFrameAutosaveName("cchouse.main")
        }
        #else
        w.setFrameAutosaveName("cchouse.main")
        #endif
        window = w
    }

    func showMainWindow() {
        guard let w = window else { return }
        if Self.runsInBackground {
            w.orderBack(nil) // still created and rendered for window-ID captures, but never in front
        } else {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        // A menu action can present its own sheet immediately after showing the window.
        DispatchQueue.main.async { [weak model] in model?.prepareRuntimeOnFirstWindow() }
        #if DEBUG
        if model.isUIPreviewMode, let menu = Self.previewMenu(environment: ProcessInfo.processInfo.environment) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self, weak w] in
                guard let w else { return }
                if menu == "1" {
                    Self.openPreviewMoreMenu(in: w)
                } else if menu == "workspace", let content = w.contentView {
                    let y = content.isFlipped ? 34 : content.bounds.maxY - 34
                    self?.workspaceMenu?.popUp(positioning: nil, at: NSPoint(x: 260, y: y), in: content)
                }
            }
        }
        #endif
    }

    #if DEBUG
    private static func openPreviewMoreMenu(in window: NSWindow) {
        guard !runsInBackground, let items = window.toolbar?.items else { return }
        for item in items.reversed() {
            if let menu = item.menuFormRepresentation?.submenu, let view = item.view {
                NSApp.activate(ignoringOtherApps: true)
                let pt = NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 4 : -4)
                menu.popUp(positioning: nil, at: pt, in: view)
                return
            }
        }
    }
    #endif

    public func windowDidResignKey(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        model?.workspaceResignedKey()
    }

    public func windowWillClose(_ notification: Notification) {
        model.global.windowFrame = window?.frameDescriptor
        #if DEBUG
        if !model.isUIPreviewMode { model.store.saveState(model.global) }
        #else
        model.store.saveState(model.global)
        #endif
    }

    // MARK: main menu

    func buildMainMenu() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let app = NSMenu(title: "cchouse")
        app.addItem(withTitle: "关于 cchouse", action: #selector(about), keyEquivalent: "").target = self
        app.addItem(withTitle: "检查更新…", action: #selector(checkUpdates), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "设置…", action: #selector(preferences), keyEquivalent: ",").target = self
        app.addItem(withTitle: ExtensionsEntrySpec.title, action: #selector(extensions), keyEquivalent: "").target = self
        app.addItem(.separator())
        let ime = app.addItem(withTitle: "中文输入条", action: #selector(toggleIME), keyEquivalent: "i")
        ime.target = self
        ime.keyEquivalentModifierMask = [.command, .shift]
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 cchouse", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = app.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "全部显示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "退出 cchouse", action: #selector(quitFromMenu), keyEquivalent: "q").target = self
        appItem.submenu = app
        main.addItem(appItem)

        // Text fields and the SwiftTerm terminal rely on the responder-chain edit actions.
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        // 视图 uses the same workspace items as the segmented picker and guest keyboard.
        let viewItem = NSMenuItem()
        let view = NSMenu(title: "视图")
        view.delegate = self
        workspaceMenu = view
        updateWorkspaceMenu()
        viewItem.submenu = view
        main.addItem(viewItem)

        let acctItem = NSMenuItem()
        let acct = NSMenu(title: "环境")
        acct.addItem(withTitle: "新建环境…", action: #selector(newAccount), keyEquivalent: "n").target = self
        let restore = acct.addItem(withTitle: "从备份恢复环境…", action: #selector(restoreBackup), keyEquivalent: "r")
        restore.target = self
        restore.keyEquivalentModifierMask = [.command, .shift]
        acct.addItem(.separator())
        acct.addItem(withTitle: "启动", action: #selector(accountPower), keyEquivalent: "").target = self
        for action in MoreMenuSpec.mainMenuActions {
            let item = acct.addItem(withTitle: action.title, action: #selector(performAccountAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action.rawValue
        }
        acctItem.submenu = acct
        main.addItem(acctItem)

        let winItem = NSMenuItem()
        let win = NSMenu(title: "窗口")
        win.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        win.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        win.addItem(.separator())
        win.addItem(withTitle: "cchouse 主窗口", action: #selector(showMain), keyEquivalent: "0").target = self
        winItem.submenu = win
        main.addItem(winItem)
        NSApp.windowsMenu = win

        let helpItem = NSMenuItem()
        let help = NSMenu(title: "帮助")
        help.addItem(withTitle: "cchouse 使用说明", action: #selector(openGuide), keyEquivalent: "").target = self
        help.addItem(withTitle: "报告问题…", action: #selector(reportIssue), keyEquivalent: "").target = self
        help.addItem(.separator())
        help.addItem(withTitle: "导出诊断包…", action: #selector(exportDiagnostics), keyEquivalent: "").target = self
        helpItem.submenu = help
        main.addItem(helpItem)
        NSApp.helpMenu = help
        return main
    }

    @objc private func about() { NSApp.activate(ignoringOtherApps: true); NSApp.orderFrontStandardAboutPanel(nil) }
    /// User-initiated update check: invokes the updater directly without opening Preferences first.
    @objc private func checkUpdates() {
        guard let model, model.canPresentGlobalSheet, model.updater.canCheckForUpdates else { return }
        model.checkForAppUpdates()
    }
    @objc private func openUpdateReminder() {
        model?.updater.openPendingReminder()
    }
    @objc private func exportDiagnostics() {
        guard let model, model.canPresentGlobalSheet else { return }
        showMainWindow()
        exportDiagnosticsAction(model)
    }
    @objc private func preferences() {
        guard model?.presentGlobalSheet(.preferences) == true else { return }
        showMainWindow()
    }
    @objc private func extensions() {
        guard model?.presentGlobalSheet(.extensions) == true else { return }
        showMainWindow()
    }
    /// ⌘⇧I lands here only while the guest view is not first responder (it handles the key itself).
    @objc private func toggleIME() {
        // Opening the bar takes the focus off the guest view: the held key's repeats must not close it again.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        guard model?.canUseIME == true else { return }
        showMainWindow()
        model.toggleIME()
    }
    @objc private func newAccount() {
        guard model?.canShowAccountEntry(.new) == true else { return }
        showMainWindow()
        model.newAccount()
    }
    @objc private func selectTab(_ sender: NSMenuItem) {
        guard let tab = (sender.representedObject as? String).flatMap(AppModel.Tab.init(rawValue:)),
              model.canSelectWorkspaceTab(tab) else { return }
        showMainWindow()
        model.setTab(tab)
    }
    @objc private func restoreBackup() {
        guard model?.canShowAccountEntry(.restore) == true else { return }
        showMainWindow()
        model.restoreBackup()
    }

    @objc private func accountPower() {
        guard let rt = model.selected, model.canPresentGlobalSheet else { return }
        showMainWindow()
        model.powerToggle(rt)
    }

    @objc private func performAccountAction(_ sender: NSMenuItem) {
        guard let rt = model.selected, model.canPresentGlobalSheet,
              let item = accountMenuItem(sender), item.isEnabled || item.action == .restart else { return }
        showMainWindow()
        model.performMoreMenuAction(item.action, for: rt)
    }

    private func accountMenuItem(_ sender: NSMenuItem) -> MoreMenuSpec.Item? {
        guard let rt = model.selected, let raw = sender.representedObject as? String,
              let action = MoreMenuSpec.Action(rawValue: raw) else { return nil }
        return model.moreMenuSpec(for: rt).items.first { $0.action == action }
    }
    static let projectURL = URL(string: "https://github.com/nana-fox/cchouse")!
    @objc func openGuide() {
        guard model?.presentGlobalSheet(.guide) == true else { return }
        showMainWindow()
    }
    @objc private func reportIssue() {
        guard let model else { return }
        let runtimeVersion = model.baseAvailable ? (model.baseVersion ?? "") : nil
        let url = MaintenanceCenter.reportIssueURL(runtimeVersion: runtimeVersion,
                                                   appVersion: MaintenanceCenter.appVersion,
                                                   appBuild: MaintenanceCenter.appBuild)
        NSWorkspace.shared.open(url)
    }

    /// ⌘N stays off until a runtime environment is installed (P0-2).
    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(quitFromMenu) {
            let refusal = menuQuitRefusal
            item.toolTip = refusal
            return !quitting && refusal == nil
        }
        if item.action == #selector(newAccount) || item.action == #selector(restoreBackup) {
            return model?.canShowAccountEntry(item.action == #selector(newAccount) ? .new : .restore) == true
        }
        if item.action == #selector(checkUpdates) {
            return model?.canPresentGlobalSheet == true && model?.updater.canCheckForUpdates == true
        }
        if item.action == #selector(openUpdateReminder) {
            return model?.updater.pendingReminderVersion != nil
        }
        if item.action == #selector(preferences) || item.action == #selector(extensions)
            || item.action == #selector(openGuide)
            || item.action == #selector(exportDiagnostics)
            || item.action == #selector(openAccount(_:)) {
            return model?.canPresentGlobalSheet == true
        }
        if item.action == #selector(toggleIME) {
            item.state = model?.imeVisible == true ? .on : .off
            return model?.canUseIME == true
        }
        if item.action == #selector(selectTab(_:)) {
            guard let model, let tab = (item.representedObject as? String).flatMap(AppModel.Tab.init(rawValue:)) else { return false }
            item.state = model.selected != nil && model.serviceID == nil && model.visibleTab == tab ? .on : .off
            return model.canSelectWorkspaceTab(tab)
        }
        if item.action == #selector(accountPower) {
            guard let rt = model.selected else { return false }
            item.title = PowerControlSpec.title(rt.vmState)
            let reason = rt.powerControl.toggleRefusal
            item.toolTip = reason
            return model.canPresentGlobalSheet && reason == nil
        }
        if item.action == #selector(performAccountAction(_:)) {
            guard let spec = accountMenuItem(item) else { return false }
            item.title = spec.title
            item.toolTip = spec.disabledReason
            return model.canPresentGlobalSheet && spec.isEnabled
        }
        return true
    }
    @objc private func showMain() { showMainWindow() }

    // MARK: menu bar extra

    func updateWorkspaceMenu() {
        guard let model, let menu = workspaceMenu else { return }
        let tabs = model.visibleTabs
        guard menu.items.compactMap({ $0.representedObject as? String }) != tabs.map(\.rawValue) else { return }
        menu.removeAllItems()
        for tab in tabs {
            let item = menu.addItem(withTitle: tab.title, action: #selector(selectTab(_:)), keyEquivalent: tab.keyEquivalent)
            item.target = self
            item.representedObject = tab.rawValue
        }
        menu.addItem(.separator())
        let toggleSidebar = menu.addItem(withTitle: "显示/隐藏侧边栏",
                                         action: #selector(NSSplitViewController.toggleSidebar(_:)),
                                         keyEquivalent: "s")
        toggleSidebar.keyEquivalentModifierMask = [.command, .control]
        menu.addItem(.separator())
        let fullScreen = menu.addItem(withTitle: "进入全屏",
                                      action: #selector(NSWindow.toggleFullScreen(_:)),
                                      keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
    }

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusMenu.delegate = self
        item.menu = statusMenu
        statusItem = item
    }

    private func refreshStatusItem() {
        guard let button = statusItem?.button, let model else { return }
        let status = AccountStatusSpec.statusBarTitle(model.runtimes.map { ($0.config.displayName, $0.accountStatus) })
        let s = NSMutableAttributedString(string: "● ", attributes: [.foregroundColor: status.dot.statusBarColor,
                                                                     .font: NSFont.systemFont(ofSize: 9)])
        s.append(NSAttributedString(string: Self.statusTitle(status.text, dev: Self.isDevBuild()),
                                    attributes: [.font: NSFont.menuBarFont(ofSize: 0)]))
        button.attributedTitle = s
    }

    /// Accounts (select → 浏览器), 打开 cchouse, 设置…, 扩展管理…, 退出. Never offers a direct-network bypass.
    public func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === workspaceMenu { updateWorkspaceMenu(); return }
        menu.removeAllItems()
        if model.runtimes.isEmpty {
            let none = NSMenuItem(title: "暂无环境", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for rt in model.runtimes {
            let item = NSMenuItem(title: rt.config.displayName, action: #selector(openAccount(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = rt.id.rawValue
            let status = rt.accountStatus
            item.image = Self.dot(status.dot.statusBarColor)
            let title = NSMutableAttributedString(string: rt.config.displayName + "   ")
            title.append(NSAttributedString(string: status.long, attributes: [.foregroundColor: NSColor.secondaryLabelColor,
                                                                              .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)]))
            item.attributedTitle = title
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "打开 cchouse", action: #selector(showMain), keyEquivalent: "").target = self
        menu.addItem(withTitle: "设置…", action: #selector(preferences), keyEquivalent: "").target = self
        menu.addItem(withTitle: ExtensionsEntrySpec.title, action: #selector(extensions), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 cchouse", action: #selector(quitFromMenu), keyEquivalent: "").target = self
        if let version = model.updater.pendingReminderVersion {
            menu.addItem(.separator())
            menu.addItem(withTitle: "有新版本 \(version)…", action: #selector(openUpdateReminder), keyEquivalent: "").target = self
        }
    }

    @objc private func openAccount(_ sender: NSMenuItem) {
        guard let model, model.canPresentGlobalSheet,
              let raw = sender.representedObject as? String, let id = AccountID(raw) else { return }
        showMainWindow()
        model.selectedID = id
        model.setTab(.browser)
    }

    static func dot(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 8, height: 8), flipped: false) { r in
            color.setFill(); NSBezierPath(ovalIn: r).fill(); return true
        }
    }
}

/// Entry point used by the `cchouse` executable.
@MainActor
public func runCCHouse(updater: (any AppUpdating)? = nil) {
    let app = NSApplication.shared
    let delegate = AppDelegate(updater: updater ?? DisabledAppUpdater())
    app.delegate = delegate
    app.setActivationPolicy(AppDelegate.runsInBackground ? .accessory : .regular)
    withExtendedLifetime(delegate) { app.run() }
}

/// The ⌘Q shutdown HUD (dark rounded panel, spinner + one line).
private struct QuitHUDView: View {
    var text: String
    var body: some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small).tint(.white)
            Text(text).font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
        }
        .padding(.horizontal, 20)
        .frame(width: 300, height: 64)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.78)))
    }
}

extension AppHostHooks {
    /// The launched App's window and menus, held weakly so the hooks never keep the delegate alive.
    static func bridging(_ delegate: AppDelegate) -> AppHostHooks {
        AppHostHooks(
            updateWorkspaceMenu: { [weak delegate] in delegate?.updateWorkspaceMenu() },
            mainWindow: { [weak delegate] in delegate?.window },
            showMainWindow: { [weak delegate] in delegate?.showMainWindow() }
        )
    }
}

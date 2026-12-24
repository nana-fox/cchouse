import AppKit
import CCHCore
import Foundation

/// Host ↔ guest clipboard bridge (vsock only, foreground account only) and guest-browser navigation, behind
/// AppModel's facade. The guest opens pages;
/// the host only decides what to show, and the CLI or app that started a login confirms it.
@MainActor
final class ClipboardOAuthCoordinator {
    private unowned let model: AppModel
    private var clipboardTimer: Timer?
    private final class ClipboardSession {
        let vm: UUID?
        var clipboard = ClipboardBridge()
        var waiters: [Int: [() -> Void]] = [:]

        init(vm: UUID?) { self.vm = vm }
    }
    private var clipboardSessions: [AccountID: ClipboardSession] = [:]
    /// Only the latest terminal link click may navigate.
    private var terminalLinkClick: UInt64 = 0
    var hostPasteboard: () -> NSPasteboard = { .general }
    /// The latest terminal copy and the pasteboard state it left. Memory only: after an app restart, or for a
    /// recreated account with the same ID, the origin is unknown and the copy counts as another environment's.
    private struct TerminalCopy {
        weak var source: AccountRuntime?
        let changeCount: Int
    }
    private var terminalCopy: TerminalCopy?

    init(model: AppModel) { self.model = model }

    deinit {
        clipboardTimer?.invalidate()
    }

    /// Foreground pushes every 0.5 s while the guest display is on screen (started with the runtime services).
    func startClipboardTimer() {
        clipboardTimer = mainTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.clipboardTick() }
    }

    /// An account left the model: its deliveries are dropped with it.
    func forgetSession(_ id: AccountID) {
        clipboardSessions[id] = nil
    }

    // MARK: clipboard bridge

    /// A programmatic focus suspends the account across boots. Deliveries belong to one VM.
    private func clipboardSession(for rt: AccountRuntime) -> ClipboardSession {
        if let session = clipboardSessions[rt.id], session.vm == rt.readyVM { return session }
        let session = ClipboardSession(vm: rt.readyVM)
        if model.clipboardPaused.contains(rt.id) { session.clipboard.programmaticFocus(rt.id) }
        clipboardSessions[rt.id] = session
        return session
    }

    func context(for rt: AccountRuntime) -> ClipboardPolicy.Context {
        ClipboardPolicy.Context(syncEnabled: rt.clipboardSyncEnabled,
                                appActive: model.hostHooks.isAppActive(),
                                windowKey: model.hostHooks.resolvedIsMainWindowKey(),
                                isSelectedAccount: model.selectedID == rt.id,
                                browserVisible: guestDisplayVisible(for: rt))
    }

    private func guestDisplayVisible(for rt: AccountRuntime) -> Bool {
        if model.visibleTab == .browser {
            if case .app = rt.desktopAppProjection.focus { return false }
            return true
        }
        if model.visibleTab == .application, rt.desktopAppProjection.installed?.hasWindow == true,
           case .app = rt.desktopAppProjection.focus { return true }
        return false
    }

    // Publish text and its origin together, without putting an account identifier on the Mac clipboard.
    // The marker survives a VM restart and disappears on a fresh Mac copy, even of identical text.
    private static let guestOrigin = NSPasteboard.PasteboardType("com.cchouse.guest-copy")

    /// Returns the pasteboard state holding the text, nil if it was not written.
    static func writeGuestText(_ text: String, to board: NSPasteboard) -> Int? {
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string), item.setData(Data(), forType: guestOrigin) else { return nil }
        let changeCount = board.clearContents()
        return board.writeObjects([item]) ? changeCount : nil
    }

    /// Terminal copies write only to the Mac. Do not mark the text as already delivered:
    /// the same environment's browser still needs it.
    func terminalCopied(_ text: String, from rt: AccountRuntime) {
        terminalCopy = Self.writeGuestText(text, to: hostPasteboard()).map { TerminalCopy(source: rt, changeCount: $0) }
    }

    /// Supply a continuation only for a queued paste key. Focus and timer pushes are automatic.
    /// Suspended after a programmatic focus (terminal link, desktop follow) until `noteUserGesture`.
    func pushHostClipboard(to rt: AccountRuntime, beforePaste: (() -> Void)?) {
        guard rt.lifecycleRefusal == nil else { beforePaste?(); return }
        sendHostClipboard(to: rt, context: context(for: rt), pasteboard: hostPasteboard(), beforePaste: beforePaste)
    }

    func sendHostClipboard(to rt: AccountRuntime, context: ClipboardPolicy.Context, pasteboard: NSPasteboard,
                           beforePaste: (() -> Void)?) {
        let session = clipboardSession(for: rt)
        let changeCount = pasteboard.changeCount
        // Only the queued paste key may forward a guest copy, except a terminal copy to its own environment.
        // Skip before hostPush records this changeCount, so a focus event or timer tick cannot consume a
        // later explicit paste.
        let ownTerminalCopy = terminalCopy?.source === rt && terminalCopy?.changeCount == changeCount
        if beforePaste == nil, !ownTerminalCopy, pasteboard.types?.contains(Self.guestOrigin) == true { return }
        let readText = { self.hostClipboardText(from: pasteboard, changeCount: changeCount) }
        switch session.clipboard.hostPush(for: rt.id, context: context, guestConnected: rt.guest.isConnected,
                                          changeCount: changeCount, text: readText) {
        case .none:
            // This pasteboard state is already on its way (focus push, timer tick): a ⌘V must not overtake it.
            if let beforePaste, session.waiters[changeCount] != nil {
                session.waiters[changeCount]?.append(beforePaste)
            } else {
                beforePaste?()
            }
        case .tooLarge:
            model.showToast("剪贴板内容编码后超过 1 MiB，未同步到环境"); beforePaste?()
        case .send(let req):
            let id = rt.id
            session.waiters[changeCount] = beforePaste.map { [$0] } ?? []
            // Capture this delivery's session. A later VM may already be waiting on the same changeCount.
            rt.guest.send(req, timeout: 2) { result in
                if case .failure = result { session.clipboard.hostPushFailed(for: id, changeCount: changeCount) }
                session.waiters.removeValue(forKey: changeCount)?.forEach { $0() }
            }
        }
    }

    private func hostClipboardText(from pasteboard: NSPasteboard, changeCount: Int) -> String? {
        guard let types = pasteboard.types else { return nil }
        let markers = BackupPassphraseClipboard.privateMarkers
        let text: String?
        if !markers.isDisjoint(with: types) {
            // The board-wide string would concatenate marked and unmarked items.
            guard let items = pasteboard.pasteboardItems else { return nil }
            text = items.filter { markers.isDisjoint(with: $0.types) }
                .compactMap { $0.string(forType: .string) }
                .joined(separator: "\n")
        } else {
            text = pasteboard.string(forType: .string)
        }
        // Another app can replace the pasteboard between inspecting its types and reading the text.
        guard pasteboard.changeCount == changeCount else { return nil }
        return text
    }

    /// A real user click / key in `rt`'s browser view (GuestDisplayView), or a user tab choice.
    func noteUserGesture(_ rt: AccountRuntime) {
        let wasPaused = model.clipboardPaused.contains(rt.id)
        clipboardSession(for: rt).clipboard.userGesture(rt.id)
        if wasPaused {
            model.clipboardPaused.remove(rt.id)
            pushHostClipboard(to: rt, beforePaste: nil)
        }
    }

    /// The app focused `rt`'s browser on its own: suspend host→guest clipboard until the user acts.
    func programmaticFocus(_ rt: AccountRuntime) {
        clipboardSession(for: rt).clipboard.programmaticFocus(rt.id)
        model.clipboardPaused.insert(rt.id)
    }

    private func clipboardTick() {
        guard model.hostHooks.isAppActive(), let rt = model.selected, rt.vmState == .running, guestDisplayVisible(for: rt) else { return }
        pushHostClipboard(to: rt, beforePaste: nil)
    }

    func guestEvent(_ rt: AccountRuntime, _ e: GuestProtocol.Event) {
        switch e {
        case .clipboardChanged(let text):
            guard ClipboardPolicy.mayExchange(context(for: rt)), ClipboardPolicy.fits(text) else { return }
            let pb = hostPasteboard()
            guard let changeCount = Self.writeGuestText(text, to: pb) else { return }
            clipboardSession(for: rt).clipboard.guestWrote(rt.id, changeCount: changeCount) // don't echo it back
        case .browserOpened:
            // The guest already opened the page in its own browser. Without a user click the host only notes it
            // for that environment: no window, account, tab or clipboard change, and no login inference.
            guard model.runtime(rt.id) === rt, rt.lifecycleRefusal == nil else { return }
            rt.browserOpened = true
        case .guiReady, .imeState, .pluginForward, .pluginState, .unknown:
            break
        }
    }

    // MARK: guest browser navigation

    /// Browser notice 「查看浏览器」: a user choice, so it counts as a gesture like any tab click.
    func viewOpenedBrowser(_ rt: AccountRuntime) {
        guard canUseNotice(rt) else { return }
        model.setTab(.browser)
    }

    /// Browser notice 「返回终端」 (manual return: the host never decides a login has finished).
    func returnToTerminal(from rt: AccountRuntime) {
        guard canUseNotice(rt) else { return }
        rt.browserOpened = false
        model.setTab(.terminal)
    }

    private func canUseNotice(_ rt: AccountRuntime) -> Bool {
        model.selected === rt && rt.browserOpened && rt.vmState == .running
            && rt.lifecycleRefusal == nil && model.canPresentGlobalSheet && !model.isQuitting
    }

    func dismissBrowserOpened(_ rt: AccountRuntime) {
        guard model.selected === rt else { return }
        rt.browserOpened = false
    }

    /// A link the user clicked in `rt`'s built-in terminal: one open request in the same guest. The browser is
    /// shown only for the latest click, once guestd accepts it on the same VM, control connection and PTY, and
    /// nothing has moved since (tab, account, sheet or dialog opened and closed, app or main window focus).
    /// A failure or timeout cannot prove the page did not open: it is reported as unconfirmed, never retried,
    /// and the link is not kept.
    func openTerminalLink(_ url: String, from rt: AccountRuntime, timeout: TimeInterval = 10) {
        guard URLPolicy.isWebURL(url), model.selected === rt, rt.lifecycleRefusal == nil,
              rt.vmState == .running, model.visibleTab == .terminal, model.canPresentGlobalSheet,
              !model.isQuitting, model.hostHooks.isAppActive(), model.hostHooks.resolvedIsMainWindowKey(),
              let pty = rt.terminal.link else { return }
        guard rt.guest.isConnected else {
            model.showToast("环境尚未连接，请稍后重试")
            return
        }
        terminalLinkClick &+= 1
        let click = terminalLinkClick
        let navigation = model.navigationGeneration
        let vm = rt.readyVM
        let channel = rt.guest.connectionGeneration
        rt.guest.send(.openURL(url), timeout: timeout) { [weak self, weak rt, weak pty] result in
            guard let self, let rt, let pty else { return }
            let model = self.model
            let current = click == self.terminalLinkClick && model.runtime(rt.id) === rt && rt.readyVM == vm
                && rt.guest.isConnected && rt.guest.connectionGeneration == channel && rt.terminal.link === pty
                && model.navigationGeneration == navigation && model.selected === rt && model.visibleTab == .terminal
                && model.canPresentGlobalSheet && !model.isQuitting && rt.lifecycleRefusal == nil && rt.vmState == .running
            guard current else { return }
            switch result {
            case .success:
                guard model.hostHooks.isAppActive(), model.hostHooks.resolvedIsMainWindowKey() else { return }
                self.showGuestBrowser(for: rt)
            case .failure:
                model.showToast("未能确认链接已在环境浏览器中打开，可切到「浏览器」查看")
            }
        }
    }

    /// 「在终端中登录」 starts the built-in Claude Code as a new terminal session through the PTY OPEN
    /// command (#549), nothing typed into a shell. An existing or connecting terminal may have a
    /// foreground task, so bring it back and let the user start login by hand (#17): the input gets
    /// the focus and the toast names the next step either way (#233).
    func loginInTerminal(_ rt: AccountRuntime) {
        guard !model.isQuitting, model.lifecycleAllowed(rt) else { return }
        if rt.vmState != .running {
            guard rt.vmState == .stopped, rt.powerControl.startRefusal == nil else { return }
        }
        model.selectedID = rt.id
        if rt.terminal.startClaudeInNewSession() {
            model.setTab(.terminal)
            return
        }
        model.tab = .terminal
        model.imeVisible = false
        noteUserGesture(rt)
        let hint: String
        switch rt.terminal.launch {
        case .shell:
            hint = "回到命令提示符后输入 claude"
        case .claude:
            hint = rt.terminal.connecting ? "连接后请在当前 Claude 会话中继续登录" : "请在当前 Claude 会话中继续登录"
        }
        model.showToast(hint, duration: 6)
        // Resolved when the hop runs: the view of the current connection, through the same sheet,
        // dialog, lifecycle and selected-tab checks as every other terminal focus.
        DispatchQueue.main.async { [weak model = self.model, weak rt] in
            guard let model, let rt else { return }
            _ = model.focusTerminalIfAllowed(rt.terminal.view, for: rt.terminal)
        }
    }

    /// Shows the guest browser after an accepted terminal link. The link comes from guest output, so this is
    /// a programmatic focus for clipboard purposes.
    func showGuestBrowser(for rt: AccountRuntime) {
        guard model.selected === rt, rt.lifecycleRefusal == nil else { return }
        programmaticFocus(rt)
        model.desktopCoordinator.recordTabChoice(.browser, in: rt)
        model.setTab(.browser, byUser: false)
    }
}

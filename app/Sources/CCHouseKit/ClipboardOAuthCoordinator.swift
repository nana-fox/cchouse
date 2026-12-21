import AppKit
import CCHCore
import Foundation

/// Host ↔ guest clipboard bridge (vsock only, foreground account only) and the oauth_url → 浏览器 →
/// 终端 login hand-off, behind AppModel's facade. `oauthPending` and `clipboardPaused` stay published on AppModel.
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
    private var oauthTimer: Timer?
    var hostPasteboard: () -> NSPasteboard = { .general }

    init(model: AppModel) { self.model = model }

    deinit {
        clipboardTimer?.invalidate()
        oauthTimer?.invalidate()
    }

    /// Foreground pushes every 0.5 s while the guest display is on screen (started with the runtime services).
    func startClipboardTimer() {
        clipboardTimer = mainTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.clipboardTick() }
    }

    /// An account left the model: its deliveries are dropped with it.
    func forgetSession(_ id: AccountID) {
        clipboardSessions[id] = nil
    }

    func cancelOAuthTimer() {
        oauthTimer?.invalidate()
        oauthTimer = nil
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

    /// Host → guest when the pasteboard changed since the last push. Completion always runs.
    /// Suspended after a programmatic focus (oauth_url, terminal link) until `noteUserGesture`.
    func pushHostClipboard(to rt: AccountRuntime, completion: (() -> Void)?) {
        guard rt.lifecycleRefusal == nil else { completion?(); return }
        sendHostClipboard(to: rt, context: context(for: rt), pasteboard: hostPasteboard(), completion: completion)
    }

    func sendHostClipboard(to rt: AccountRuntime, context: ClipboardPolicy.Context, pasteboard: NSPasteboard,
                           completion: (() -> Void)?) {
        let session = clipboardSession(for: rt)
        let changeCount = pasteboard.changeCount
        let readText = { self.hostClipboardText(from: pasteboard, changeCount: changeCount) }
        switch session.clipboard.hostPush(for: rt.id, context: context, guestConnected: rt.guest.isConnected,
                                          changeCount: changeCount, text: readText) {
        case .none:
            // This pasteboard state is already on its way (focus push, timer tick): a ⌘V must not overtake it.
            if let completion, session.waiters[changeCount] != nil {
                session.waiters[changeCount]?.append(completion)
            } else {
                completion?()
            }
        case .tooLarge:
            model.showToast("剪贴板内容编码后超过 1 MiB，未同步到环境"); completion?()
        case .send(let req):
            let id = rt.id
            session.waiters[changeCount] = completion.map { [$0] } ?? []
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
            pushHostClipboard(to: rt, completion: nil)
        }
    }

    /// The app focused `rt`'s browser on its own: suspend host→guest clipboard until the user acts.
    func programmaticFocus(_ rt: AccountRuntime) {
        clipboardSession(for: rt).clipboard.programmaticFocus(rt.id)
        model.clipboardPaused.insert(rt.id)
    }

    private func clipboardTick() {
        guard model.hostHooks.isAppActive(), let rt = model.selected, rt.vmState == .running, guestDisplayVisible(for: rt) else { return }
        pushHostClipboard(to: rt, completion: nil)
    }

    func recordTerminalClipboardCopy(for rt: AccountRuntime, changeCount: Int) {
        guard model.runtime(rt.id) === rt else { return }
        clipboardSession(for: rt).clipboard.guestWrote(rt.id, changeCount: changeCount)
    }

    func guestEvent(_ rt: AccountRuntime, _ e: GuestProtocol.Event) {
        switch e {
        case .clipboardChanged(let text):
            guard ClipboardPolicy.mayExchange(context(for: rt)), ClipboardPolicy.fits(text) else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            clipboardSession(for: rt).clipboard.guestWrote(rt.id, changeCount: pb.changeCount) // don't echo it back
        case .oauthURL:
            // cch-guestd already opened the URL in guest Chromium; bring that browser forward — as a
            // programmatic focus, so the host clipboard is not pushed until the user acts in it.
            programmaticFocus(rt)
            model.hostHooks.showMainWindow()
            model.selectedID = rt.id
            model.oauthPending = rt.id
            model.setTab(.browser, byUser: false)
            watchOAuth(rt)
        case .guiReady, .imeState, .pluginForward, .pluginState, .unknown:
            break
        }
    }

    // MARK: OAuth

    /// Returns to the terminal once `claude_status` reports a login.
    private func watchOAuth(_ rt: AccountRuntime) {
        oauthTimer?.invalidate()
        let started = Date()
        oauthTimer = mainTimer(withTimeInterval: 3, repeats: true) { [weak self, weak rt] t in
            guard let self, let rt, self.model.oauthPending == rt.id, self.model.runtime(rt.id) === rt else {
                t.invalidate()
                if let self, self.oauthTimer === t { self.oauthTimer = nil }
                return
            }
            guard Date().timeIntervalSince(started) < 600 else {
                t.invalidate()
                self.oauthTimer = nil
                self.model.oauthPending = nil
                self.model.showToast("\(rt.config.displayName) 的登录等待已超时，可在终端重新运行 claude 登录")
                return
            }
            rt.guest.send(.claudeStatus) { [weak self, weak rt] r in
                guard let self, let rt, self.oauthTimer === t,
                      self.model.runtime(rt.id) === rt,
                      case .success(let body) = r, ClaudeStatus(body: body).loggedIn else { return }
                self.finishOAuth(rt)
            }
        }
    }

    func finishOAuth(_ rt: AccountRuntime) {
        guard model.oauthPending == rt.id else { return }
        oauthTimer?.invalidate()
        oauthTimer = nil
        model.oauthPending = nil
        guard model.runtime(rt.id) === rt else { return }
        if model.selectedID == rt.id { model.setTab(.terminal, byUser: false) }
        rt.refreshClaudeStatus()
        model.showToast("\(rt.config.displayName) 已登录")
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

    /// Login banner 「取消」 (Issue #12): stop waiting, go back to that account's terminal if it is the one
    /// on screen (never booting it), and say how to start over.
    func cancelOAuth() {
        let id = model.oauthPending
        model.oauthPending = nil
        oauthTimer?.invalidate()
        oauthTimer = nil
        guard let id else { return }
        if model.selectedID == id, model.tab != .terminal {
            if model.selected?.vmState == .running { model.setTab(.terminal, byUser: false) } else { model.tab = .terminal; model.imeVisible = false }
        }
        // A built-in Claude is the session's own process (#549): Ctrl+C ends the session, no shell remains.
        let terminal = model.selectedID == id ? model.selected?.terminal : nil
        if let terminal, terminal.isLive, terminal.launch == .claude {
            model.showToast("已取消登录。若仍在等授权码，按 Ctrl+C 结束后点「登录」重试", duration: 6)
        } else if let terminal, terminal.isLive {
            model.showToast("已取消登录。若仍在等授权码，按 Ctrl+C 再输入 claude", duration: 6)
        } else {
            model.showToast("已取消登录，可点「登录」重试")
        }
    }

    /// Links clicked in the built-in terminal open in the guest browser.
    /// The link comes from guest output, so this is a programmatic focus for clipboard purposes.
    func showGuestBrowser(for rt: AccountRuntime) {
        guard rt.lifecycleRefusal == nil else { return }
        programmaticFocus(rt)
        model.selectedID = rt.id
        model.setTab(.browser, byUser: false)
    }
}

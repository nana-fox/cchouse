import AppKit
import CCHCore
import Foundation
import SwiftTerm
import Virtualization

/// SwiftTerm's standard Copy writes directly to the Mac pasteboard, bypassing OSC 52.
@MainActor
private final class EnvironmentTerminalView: TerminalView {
    var copySelection: ((String) -> Void)?
    private var needsFirstPaint = true
    private var paintScheduled = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsFirstPaint = true
        scheduleFirstPaint()
    }

    // SwiftTerm pauses its frame driver in fully occluded windows. AppKit can still
    // draw the window, but needsDisplay alone only repaints the previous snapshot.
    func scheduleFirstPaint() {
        guard needsFirstPaint, !paintScheduled, let window else { return }
        guard !window.occlusionState.contains(.visible) else { needsFirstPaint = false; return }
        paintScheduled = true
        // Coalesce the initial reads and let SwiftTerm consume its dirty signal
        // outside the frame driver's 16 ms resume limit.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(32)) { [weak self] in
            guard let self else { return }
            self.paintScheduled = false
            guard let window = self.window, !window.occlusionState.contains(.visible),
                  !window.isMiniaturized, !self.isHiddenOrHasHiddenAncestor, !self.bounds.isEmpty,
                  self.suspendsRenderingWhenNotVisible else { return }
            // Control-only output can arrive well before the first printable row.
            guard self.visibleRowsText(0..<self.terminalDimensions.rows).contains(where: { !$0.isEmpty }) else { return }
            self.needsFirstPaint = false
            self.suspendsRenderingWhenNotVisible = false
            self.suspendsRenderingWhenNotVisible = true
            self.needsDisplay = true
        }
    }

    override func copy(_ sender: Any) {
        guard let text = getSelection() else { return }
        copySelection?(text)
    }
}

/// The built-in terminal tab: SwiftTerm ↔ vsock 1025 PTY frames. One live session per account.
/// A view belongs to one PTY connection: it persists across tab switches while that connection
/// lives, and the next connection gets a fresh view so no terminal mode, input or callback of the
/// previous one reaches the new shell (#549).
@MainActor
final class TerminalSession: NSObject, ObservableObject, TerminalViewDelegate {
    @Published private(set) var isLive = false
    @Published private(set) var connecting = false
    @Published var cwd: String? {
        didSet { if cwd != nil { cwdIsHome = false } }
    }
    /// `cwd == nil` because the user picked (or the shell reported) the guest home, as opposed to
    /// no directory chosen yet: the next connection then opens at home, not in the default project.
    private(set) var cwdIsHome = false

    /// What a connection runs: the user's login shell, or the built-in Claude Code started through
    /// the OPEN frame's `cmd` (never typed into a shell).
    enum Launch: Equatable { case shell, claude }

    /// How the last connection ended; nil while live, connecting, or before the first one.
    enum Ended: Equatable {
        case exited(code: Int)
        case startFailed(reason: String)
        case disconnected
        case connectFailed
    }

    /// The fixed guest path of the built-in Claude Code launcher.
    nonisolated static let claudeCommand = ["/usr/local/bin/claude"]

    /// The kind of the current (including dialing) or last connection.
    @Published private(set) var launch: Launch = .shell
    @Published private(set) var ended: Ended?
    /// A built-in Claude launch requested for the next new connection. Consumed once, when dialing starts.
    private(set) var pendingLaunch: Launch?

    /// The colors the view draws with; the tab chrome (`TerminalChrome`) uses the same palette so no seam shows.
    private(set) var palette = TerminalPalette.dark

    /// One PTY connection's plumbing. The reader is *owned* here: a reader that only lives in a local
    /// variable of `adopt` would be released on return and the terminal would never receive a byte
    /// (the "white cursor, no prompt" bug). Writes go through a per-connection `SerialFDWriter`.
    /// Teardown (#111) is `FDConnection`'s: stop the read source and wait for it to unregister →
    /// cancel and drain writes → release the fd, exactly once — also when the session is deallocated
    /// while live.
    final class Link {
        let generation: Int
        private let io: FDConnection
        var writer: SerialFDWriter { io.writer }
        init(fd: Int32, generation: Int, owner: AnyObject?, release: @escaping () -> Void,
             onData: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable () -> Void) {
            self.generation = generation
            io = FDConnection(reader: FDReadSource(fd: fd, label: "cchouse.pty.read.\(generation)", onData: onData, onEnd: onEnd),
                              writer: SerialFDWriter(fd: fd, generation: generation, label: "cchouse.pty.write"),
                              // The release keeps `owner` (the VZ connection that owns `fd`) alive: even when
                              // teardown is queued to main from a background deinit, the owner cannot close
                              // the fd before the reader is cancelled and the writer drained.
                              release: { release(); withExtendedLifetime(owner) {} })
        }
        func tearDown() { io.tearDown() }
    }

    private weak var runtime: AccountRuntime?
    private(set) var link: Link?
    private var generation = 0
    /// Bumped by every ensureOpen / close: a connect that completes for an older attempt is discarded.
    private var attempt = 0
    private var decoder = PTYFrameDecoder()
    private var size = (cols: 120, rows: 36)
    #if DEBUG
    private var previewSeeded = false
    #endif

    private var currentView: EnvironmentTerminalView?
    /// Where the tab mounts the view, so a replaced view swaps in place without a SwiftUI update.
    private weak var container: NSView?

    /// The view of the current (or last) connection. Only this view's callbacks are honored.
    var view: TerminalView {
        if let currentView { return currentView }
        let v = makeView(frame: NSRect(x: 0, y: 0, width: 900, height: 560),
                         font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular))
        currentView = v
        return v
    }

    private func makeView(frame: NSRect, font: NSFont) -> EnvironmentTerminalView {
        let v = EnvironmentTerminalView(frame: frame, font: font)
        v.copySelection = { [weak self] text in self?.copyToHost(text) }
        v.terminalDelegate = self
        v.optionAsMetaKey = true
        TerminalSession.install(palette, on: v)
        return v
    }

    /// Puts the current view into the tab's container (idempotent) and gives it the input focus when allowed.
    func mount(in container: NSView) {
        self.container = container
        let v = view
        guard v.superview !== container else { return }
        v.removeFromSuperview()
        v.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: container.leadingAnchor), v.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            v.topAnchor.constraint(equalTo: container.topAnchor), v.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        DispatchQueue.main.async { [weak container, weak v, weak self] in
            guard let container, let v, let self, v.superview === container, v === self.currentView else { return }
            _ = AppModel.shared?.focusTerminalIfAllowed(v, for: self)
        }
    }

    /// A new PTY connection never inherits an earlier view, including the placeholder shown before the
    /// first connection: its mouse/focus/keyboard modes, IME composition, keys queued while dialing,
    /// selection and screen stay with the retired view, whose callbacks go nowhere. Size, font and
    /// colors carry over. A live connection keeps its view across tab switches (`mount`).
    private func replaceViewForNewConnection() {
        guard let old = currentView else { return }
        retireCurrentView()
        let fresh = makeView(frame: old.frame, font: old.font)
        old.removeFromSuperview()
        currentView = fresh
        if let container {
            mount(in: container)
            // Resizing an ended view cannot update the cached size. A fresh view that fits its
            // container already may never send a resize, so use its grid for OPEN.
            let grid = fresh.terminalDimensions
            size = (grid.cols, grid.rows)
        }
    }

    /// Recolors the view (16 ANSI colors included) in place; a no-op when nothing changed, so SwiftUI
    /// refreshes never repaint the terminal.
    func apply(_ palette: TerminalPalette) {
        guard palette != self.palette else { return }
        self.palette = palette
        TerminalSession.install(palette, on: view)
    }

    /// The palette's 16 ANSI colors in SwiftTerm's 16-bit channels (internal for tests).
    static func ansiColors(_ p: TerminalPalette) -> [SwiftTerm.Color] {
        p.ansi.map { SwiftTerm.Color(red: UInt16($0.red) * 257, green: UInt16($0.green) * 257, blue: UInt16($0.blue) * 257) }
    }

    private static func install(_ p: TerminalPalette, on v: TerminalView) {
        v.installColors(ansiColors(p))
        v.nativeBackgroundColor = p.background.nsColor
        v.nativeForegroundColor = p.foreground.nsColor
        v.caretColor = p.cursor.nsColor
        v.caretTextColor = p.background.nsColor
        v.selectedTextBackgroundColor = p.selection.nsColor
        v.needsDisplay = true
    }

    init(runtime: AccountRuntime?) {
        self.runtime = runtime
    }

    /// Opens a PTY in `cwd` (guest path) if none is live.
    func ensureOpen(cwd: String?) {
        #if DEBUG
        if runtime?.isShowcasePreviewAccount == true {
            seedPreviewTranscriptIfNeeded(cwd: cwd)
            return
        }
        #endif
        guard !isLive, !connecting, let runtime, runtime.lifecycleRefusal == nil, let vm = runtime.vm, runtime.vmState == .running else { return }
        let cwd = availableCwd(cwd, in: runtime)
        let launch = beginConnecting()
        self.cwd = cwd
        attempt += 1
        let mine = attempt
        Vsock.connectRetrying(vm, port: VsockPort.pty, attempts: 60) { [weak self] r in
            guard let self, self.attempt == mine else {
                if case .success(let conn) = r { conn.close() } // superseded (closed / VM restarted)
                return
            }
            self.connecting = false
            switch r {
            case .failure(let e):
                self.connectFailed(e.localizedDescription)
            case .success(let conn):
                guard runtime.lifecycleRefusal == nil, runtime.vm === vm else { conn.close(); return }
                self.adopt(fd: conn.fileDescriptor, owner: conn, release: { conn.close() }, cwd: cwd, launch: launch)
            }
        }
    }

    /// The single entry for 「open the terminal if it should be open」: first visit, tab switch, VM up.
    /// The directory is the last one (home included), else the account default. A connection that
    /// ended (exit, start failure, disconnect, failed dial) stays ended: only 「新开终端」 or an explicit
    /// new Claude launch dials again, never a tab switch, Enter or the directory menu.
    func openIfNeeded() {
        guard let runtime, runtime.vmState == .running else { return }
        if needsExplicitNewSession, pendingLaunch == nil { return }
        let fallback = cwdIsHome ? nil : AppModel.defaultTerminalCwd(runtime.config, isSamePathMounted: runtime.isSamePathMounted)
        ensureOpen(cwd: cwd ?? fallback)
    }

    /// 「新开终端」: a plain login shell (empty `cmd`), never a replay of the last command.
    func openNewShell() {
        guard !isLive, !connecting else { return }
        pendingLaunch = nil
        ended = nil
        launch = .shell
        openIfNeeded()
    }

    /// True after any connection ended or failed to connect, until 「新开终端」 or a new Claude launch.
    var needsExplicitNewSession: Bool { ended != nil }

    /// Requests the built-in Claude for the next new connection (#549). Only when no connection is
    /// live or being dialed: a running shell or program is never typed into.
    func startClaudeInNewSession() -> Bool {
        guard !isLive, !connecting, runtime?.lifecycleRefusal == nil else { return false }
        pendingLaunch = .claude
        ended = nil
        return true
    }

    nonisolated static func connectionFailureText(_ message: String) -> String {
        "\r\n\u{1b}[31m无法连接终端服务：\(message)\u{1b}[0m\r\n\u{1b}[2m[\(newTerminalHint)]\u{1b}[0m\r\n"
    }

    /// A project directory that is gone or not mounted opens the share root instead. Internal for tests.
    func availableCwd(_ cwd: String?, in runtime: AccountRuntime) -> String? {
        guard let cwd, let folder = runtime.config.sharedFolders.first(where: { $0.hostPath == cwd || $0.guestMount == cwd })
        else { return cwd }
        switch runtime.folderUnavailable(folder) {
        case .missing?, .needsReauthorization?, .notMounted?: return runtime.config.shareRoot
        case .samePathPending?, nil:
            return folder.hostPath == cwd && !runtime.isSamePathMounted(folder.shareName) ? runtime.config.shareRoot : cwd
        }
    }

    /// Takes over a connected PTY stream (`fd` belongs to `owner`; `release` closes it). Internal for tests.
    /// A directory that became unusable while connecting opens `~/share` instead (checked again here).
    func adopt(fd: Int32, owner: AnyObject?, release: @escaping () -> Void, cwd: String?, launch: Launch? = nil) {
        let requested = cwd
        let cwd = runtime.map { availableCwd(requested, in: $0) } ?? requested
        if cwd != requested { self.cwd = cwd }
        let launch = launch ?? pendingLaunch ?? .shell
        pendingLaunch = nil
        retireLink() // never two live connections; the old writer and reader go first
        replaceViewForNewConnection()
        self.launch = launch
        ended = nil
        sawOutput = false
        generation += 1
        let gen = generation
        let l = Link(fd: fd, generation: gen, owner: owner, release: release, onData: { [weak self] data in
            DispatchQueue.main.async { self?.received(data, generation: gen) }
        }, onEnd: { [weak self] in
            DispatchQueue.main.async { self?.received(nil, generation: gen) }
        })
        link = l
        decoder = PTYFrameDecoder()
        isLive = true
        write(.open(cols: size.cols, rows: size.rows, cwd: cwd, cmd: launch == .claude ? Self.claudeCommand : []))
    }

    /// Whether the current connection has produced any output (a launch error before it is a start failure).
    private var sawOutput = false

    /// Bytes from link `generation`'s reader; `nil` is EOF or a read error. Stale links are ignored.
    private func received(_ data: Data?, generation gen: Int) {
        guard self.link?.generation == gen else { return }
        guard let data else { return finish(.disconnected) }
        do {
            for f in try self.decoder.feed(data) { self.handle(f) }
        } catch {
            finish(.disconnected)
        }
    }

    /// A repeat login during the dial needs to know which process this connection will start.
    private func beginConnecting() -> Launch {
        launch = pendingLaunch ?? .shell
        pendingLaunch = nil
        connecting = true
        return launch
    }

    /// Tests simulate a vsock connection that has yet to complete.
    func markConnectingForTests() { _ = beginConnecting() }

    /// A dial that never connected ends like any other connection: no automatic retry as a shell.
    private func connectFailed(_ message: String) {
        ended = .connectFailed
        retireCurrentView()
        view.feed(text: Self.connectionFailureText(message))
    }

    func recordConnectFailureForTests(_ message: String) { connectFailed(message) }

    private func handle(_ f: PTYFrame) {
        guard link != nil else { return }
        switch f.kind {
        case .data:
            sawOutput = true
            view.feed(byteArray: ArraySlice(f.payload))
            currentView?.scheduleFirstPaint()
        case .exit: finish(.exited(code: f.exitCode ?? 1))
        case .error:
            let reason = Self.sanitizedReason(f.errorMessage)
            if launch == .claude, !sawOutput {
                finish(.startFailed(reason: reason))
            } else {
                view.feed(text: "\r\n\u{1b}[31m\(reason)\u{1b}[0m\r\n")
                finish(.disconnected)
            }
        default: break
        }
    }

    /// A guest error message for display: single line, no control characters, bounded length.
    nonisolated static func sanitizedReason(_ raw: String?) -> String {
        let cleaned = String((raw ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return "未知错误" }
        return cleaned.count > 120 ? String(cleaned.prefix(120)) + "…" : cleaned
    }

    /// Short status for the toolbar after a connection ended; nil while live or before any connection.
    nonisolated static func endedStatus(_ ended: Ended?, launch: Launch) -> String? {
        guard let ended else { return nil }
        switch (launch, ended) {
        case (_, .connectFailed): return "无法连接终端服务"
        case (.claude, .exited(let code)): return "Claude 已退出（\(code)）"
        case (.claude, .startFailed(let reason)): return "Claude 未能启动：\(reason)"
        case (.claude, .disconnected): return "Claude 会话已断开"
        case (.shell, .exited(let code)): return "进程已退出（\(code)）"
        case (.shell, .startFailed(let reason)): return "终端未能启动：\(reason)"
        case (.shell, .disconnected): return "会话已结束"
        }
    }

    /// Terminal modes the retired program may have left on the ended view: mouse, focus, bracketed
    /// paste, application cursor and Kitty keyboard. The ended view has no delegate any more; this
    /// only stops it from still looking (and encoding input) like the retired program.
    private static let inputModeReset = "\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1005l\u{1b}[?1006l\u{1b}[?1015l"
        + "\u{1b}[?1004l\u{1b}[?2004l\u{1b}[?1l\u{1b}[<99u"

    /// The one exit path for EOF, read/protocol error, write failure, EXIT and ERROR: writer and
    /// reader go first, then the ended view says what happened.
    private func finish(_ outcome: Ended) {
        guard link != nil else { return }
        retireLink()
        ended = outcome
        let status = Self.endedStatus(outcome, launch: launch) ?? "会话已结束"
        view.feed(text: Self.inputModeReset + "\r\n\u{1b}[2m[\(status)。\(Self.newTerminalHint)]\u{1b}[0m\r\n")
    }

    nonisolated static let newTerminalHint = "点工具栏「新开终端」打开普通 Shell"

    /// Writer and reader go first; then the connection's view loses its delegate, so even callbacks
    /// SwiftTerm already queued (keys, Enter, resize, links, OSC 52) find no one. The view stays on
    /// screen to show how the session ended until the next connection replaces it.
    private func retireLink() {
        let l = link
        link = nil
        l?.tearDown()
        isLive = false
        if l != nil { retireCurrentView() }
    }

    /// The current view keeps showing what happened but loses its delegate and IME composition, and the
    /// next connection replaces it. Used when a connection ends, when a dial fails or is cancelled, and
    /// by every `adopt`: input composed or queued in that view must never reach a later shell.
    private func retireCurrentView() {
        guard let v = currentView else { return }
        v.terminalDelegate = nil
        if v.hasMarkedText() { v.unmarkText() }
    }

    /// Only the view of the live connection may call back.
    private func accepts(_ source: TerminalView) -> Bool {
        source === currentView && link != nil
    }

    func close() {
        attempt += 1
        let wasDialing = connecting
        retireLink()
        if wasDialing { retireCurrentView() } // cancelled dial
        connecting = false
        pendingLaunch = nil
        ended = nil
        launch = .shell
    }

    enum ChangeDirectoryOutcome: Equatable {
        /// No connection was live: the terminal opens (or will open) in the directory.
        case opened
        case invalidPath
        /// A connection is live or being dialed: nothing is typed; the user may copy this command.
        case copyCommand(String)
        /// The directory became unusable (checked by the caller).
        case refused
        /// The last connection ended: the menu does not dial; 「新开终端」 comes first.
        case needsNewTerminal
    }

    nonisolated static func cdCommand(for guestPath: String) -> String? {
        guard !guestPath.unicodeScalars.contains(where: { ["\0", "\r", "\n"].contains($0) }) else { return nil }
        if guestPath == "~" { return "cd" }
        let quoted = "'" + guestPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "cd \(quoted)"
    }

    /// Parses an OSC 7 working-directory URI (`file://host/path`) or raw absolute path from the guest shell.
    nonisolated static func parseOSC7Directory(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let path: String
        if raw.hasPrefix("/") {
            path = raw
        } else if let url = URL(string: raw), url.scheme?.lowercased() == "file" {
            path = url.path
        } else {
            return nil
        }
        guard !path.isEmpty, path.hasPrefix("/"),
              !path.unicodeScalars.contains(where: { ["\0", "\r", "\n"].contains($0) }) else { return nil }
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// Directory picker (#549). Nothing is ever typed into a connection: the input line of a live shell
    /// is unknown (half a command, a TUI, a password prompt), and a connection being dialed may not be
    /// at a prompt either. Those get the `cd` command for the user to copy; otherwise the next
    /// connection opens in the directory (re-checked by `availableCwd`). A path with NUL or a line
    /// break is refused: it would end the `cd` line and run the rest as a command.
    func requestChangeDirectory(_ guestPath: String) -> ChangeDirectoryOutcome {
        guard let command = Self.cdCommand(for: guestPath) else { return .invalidPath }
        if isLive || connecting { return .copyCommand(command) }
        if needsExplicitNewSession { return .needsNewTerminal }
        if guestPath == "~" {
            cwd = nil
            cwdIsHome = true
        } else {
            cwd = guestPath
        }
        openIfNeeded()
        return .opened
    }

    /// Only through the live link's own writer: after close nothing reaches the (possibly reused) fd.
    private func write(_ frame: PTYFrame) {
        guard runtime?.lifecycleRefusal == nil else { return }
        guard let l = link else { return }
        let gen = l.generation
        l.writer.write(frame.encoded()) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.link?.generation == gen else { return }
                self.finish(.disconnected) // peer gone: show it instead of typing into the void
            }
        }
    }

    // MARK: TerminalViewDelegate

    // Every callback first checks that it comes from the current view: a retired view's queued
    // keystrokes, focus/mouse reports, resizes or OSC updates never reach the next connection.

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard accepts(source), isLive else { return }
        write(.data(Data(data)))
    }

    /// The placeholder before a connection also reports its size, so the first OPEN fits the tab.
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard source === currentView, source.terminalDelegate === self else { return }
        size = (newCols, newRows)
        if isLive { write(.resize(cols: newCols, rows: newRows)) }
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard accepts(source), isLive, let parsed = Self.parseOSC7Directory(directory) else { return }
        if FolderPolicy.guestDisplay(parsed) == "~" {
            cwd = nil
            cwdIsHome = true
        } else {
            cwd = parsed
        }
    }
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func bell(source: TerminalView) { NSSound.beep() }

    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        // Links from guest output open inside the guest browser (keeps the session on the account's IP).
        let url = request.link
        guard accepts(source), isLive, let runtime, runtime.lifecycleRefusal == nil else { return }
        AppModel.shared?.openTerminalLink(url, from: runtime)
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}

    /// Selection copy and OSC 52, wired by AppModel to the clipboard coordinator.
    var onCopy: ((String) -> Void)?

    func copyToHost(_ text: String) { onCopy?(text) }

    /// OSC 52 from guest programs: only into the host pasteboard while this terminal is in front.
    func clipboardCopy(source: TerminalView, content: Data) {
        guard accepts(source), NSApp.isActive, source.window?.isKeyWindow == true, let runtime, runtime.clipboardSyncEnabled,
              content.count <= GuestProtocol.clipboardMax, let text = String(data: content, encoding: .utf8) else { return }
        copyToHost(text)
    }

    /// Guests never read the host pasteboard via OSC 52; paste goes through ⌘V explicitly.
    func clipboardRead(source: TerminalView) -> Data? { nil }

    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
    func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { nil }
    func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
    func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
    func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }

    #if DEBUG
    private func seedPreviewTranscriptIfNeeded(cwd: String?) {
        let dir: String
        if let first = runtime?.config.sharedFolders.first?.guestMount, cwd == nil || cwd == FolderPolicy.guestShareRoot {
            dir = first
        } else {
            dir = cwd ?? FolderPolicy.guestShareRoot + "/web-app"
        }
        self.cwd = dir
        guard !previewSeeded else { return }
        previewSeeded = true
        let shortDir = FolderPolicy.guestDisplay(dir)
        let cwdPlain = "cwd: \(shortDir) · isolated gateway active"
        let innerWidth = max(57, cwdPlain.count + 3)
        func boxLine(_ plain: String, _ styled: String) -> String {
            let pad = max(1, innerWidth - 1 - plain.count)
            return "\u{1b}[38;5;244m│\u{1b}[0m \(styled)\(String(repeating: " ", count: pad))\u{1b}[38;5;244m│\u{1b}[0m\r\n"
        }
        let headerPlain = "Claude Code v2.1.334 · work (203.0.113.19 · Tokyo)"
        let headerStyled = "\u{1b}[1mClaude Code\u{1b}[0m \u{1b}[38;5;245mv2.1.334 · work (203.0.113.19 · Tokyo)\u{1b}[0m"
        let cwdStyled = "\u{1b}[38;5;245m\(cwdPlain)\u{1b}[0m"
        let border = String(repeating: "─", count: innerWidth)
        let lines = [
            "\u{1b}[38;5;75m\(shortDir)\u{1b}[0m \u{1b}[2m$\u{1b}[0m claude\r\n",
            "\r\n",
            "\u{1b}[38;5;244m╭\(border)╮\u{1b}[0m\r\n",
            boxLine(headerPlain, headerStyled),
            boxLine(cwdPlain, cwdStyled),
            "\u{1b}[38;5;244m╰\(border)╯\u{1b}[0m\r\n",
            "\r\n",
            "\u{1b}[1m>\u{1b}[0m Refactor the retry loop in api_client.ts and add unit tests\r\n",
            "\r\n",
            "\u{1b}[32m●\u{1b}[0m \u{1b}[1mRead\u{1b}[0m src/api_client.ts (142 lines)\r\n",
            "\u{1b}[32m●\u{1b}[0m \u{1b}[1mUpdate\u{1b}[0m src/api_client.ts (+18, -27)\r\n",
            "\u{1b}[32m●\u{1b}[0m \u{1b}[1mBash\u{1b}[0m npm test -- api_client.test.ts\r\n",
            "  \u{1b}[32m✓\u{1b}[0m 4 passed (118ms)\r\n",
            "\r\n",
            "Simplified the retry loop with exponential backoff and verified all 4 tests pass.\r\n",
            "\r\n",
            "\u{1b}[38;5;75m>\u{1b}[0m ",
        ]
        view.feed(text: lines.joined())
    }
    #endif
}

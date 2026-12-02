import AppKit
import CCHCore
import Foundation
import SwiftTerm
import Virtualization

/// The built-in terminal tab: SwiftTerm ↔ vsock 1025 PTY frames. One live session per account;
/// the view persists across tab switches.
final class TerminalSession: NSObject, ObservableObject, TerminalViewDelegate {
    @Published private(set) var isLive = false
    @Published private(set) var connecting = false
    @Published var cwd: String?
    /// First-use Claude Code install as read from this terminal's output (Issue #18 banner).
    @Published private(set) var claudeInstall: ClaudeInstallPhase = .idle

    /// Same color as the terminal tab's chrome (Tabs.swift `Color(hex: 0x13161D)`, sRGB) so no seam shows.
    static let background = NSColor(srgbRed: 0x13 / 255.0, green: 0x16 / 255.0, blue: 0x1D / 255.0, alpha: 1)

    /// One PTY connection's plumbing. The read handle is *owned* here: a FileHandle that only lives in a
    /// local variable is released when `adopt` returns, its readability source goes with it, and the
    /// terminal never receives a byte (the "white cursor, no prompt" bug). Writes go through a
    /// per-connection `SerialFDWriter` that is cancelled and drained before the fd is released.
    final class Link {
        let readHandle: FileHandle
        let writer: SerialFDWriter
        private let owner: AnyObject?
        private let release: () -> Void
        init(fd: Int32, generation: Int, owner: AnyObject?, release: @escaping () -> Void) {
            readHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            writer = SerialFDWriter(fd: fd, generation: generation, label: "cchouse.pty.write")
            self.owner = owner
            self.release = release
        }
        /// Stop reading → cancel and drain writes → release the fd (in that order, like GuestChannel).
        func tearDown() {
            readHandle.readabilityHandler = nil
            writer.cancelAndDrain()
            release()
        }
    }

    private weak var runtime: AccountRuntime?
    private(set) var link: Link?
    private var generation = 0
    /// Bumped by every ensureOpen / close: a connect that completes for an older attempt is discarded.
    private var attempt = 0
    private var decoder = PTYFrameDecoder()
    private var size = (cols: 120, rows: 36)
    /// Typed into the next session once it opens (`run` before the PTY is up). Internal for tests.
    private(set) var pendingInput: Data?
    private var installMonitor: ClaudeInstallMonitor

    lazy var view: TerminalView = {
        let v = TerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 560),
                             font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular))
        v.terminalDelegate = self
        v.optionAsMetaKey = true
        v.nativeBackgroundColor = TerminalSession.background
        v.nativeForegroundColor = NSColor(calibratedWhite: 0.9, alpha: 1)
        return v
    }()

    init(runtime: AccountRuntime?, now: @escaping () -> Date = Date.init) {
        self.runtime = runtime
        installMonitor = ClaudeInstallMonitor(now: now)
    }

    /// Opens a PTY in `cwd` (guest path) if none is live.
    func ensureOpen(cwd: String?) {
        guard !isLive, !connecting, let runtime, let vm = runtime.vm, runtime.vmState == .running else { return }
        connecting = true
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
                self.view.feed(text: "\r\n\u{1b}[31m无法连接终端服务：\(e.localizedDescription)\u{1b}[0m\r\n")
            case .success(let conn):
                self.adopt(fd: conn.fileDescriptor, owner: conn, release: { conn.close() }, cwd: cwd)
            }
        }
    }

    /// Takes over a connected PTY stream (`fd` belongs to `owner`; `release` closes it). Internal for tests.
    func adopt(fd: Int32, owner: AnyObject?, release: @escaping () -> Void, cwd: String?) {
        link?.tearDown() // never two live connections
        generation += 1
        let l = Link(fd: fd, generation: generation, owner: owner, release: release)
        link = l
        decoder = PTYFrameDecoder()
        isLive = true
        l.readHandle.readabilityHandler = { [weak self, weak l] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil } // stop the EOF event flood
            DispatchQueue.main.async {
                guard let self, let l, self.link === l else { return }
                if data.isEmpty { self.ended(code: nil); return }
                do {
                    for f in try self.decoder.feed(data) { self.handle(f) }
                } catch {
                    self.ended(code: nil)
                }
            }
        }
        write(.open(cols: size.cols, rows: size.rows, cwd: cwd, cmd: []))
        if let pending = pendingInput {
            pendingInput = nil
            write(.data(pending)) // the PTY buffers it until the shell reads its first line
        }
    }

    /// Types `command` + Enter into the shell (「在终端中登录」 runs `claude`): now if the session is
    /// live, else as soon as it opens. Ctrl-U first clears anything half-typed on the prompt.
    func run(_ command: String) {
        let bytes = Data(("\u{15}" + command + "\r").utf8)
        if isLive { write(.data(bytes)) } else { pendingInput = bytes }
    }

    private func handle(_ f: PTYFrame) {
        switch f.kind {
        case .data:
            view.feed(byteArray: ArraySlice(f.payload))
            ingest(f.payload)
        case .exit: ended(code: f.exitCode)
        case .error: view.feed(text: "\r\n\u{1b}[31m\(f.errorMessage ?? "error")\u{1b}[0m\r\n"); ended(code: nil)
        default: break
        }
    }

    /// PTY output → install state. Internal for tests.
    func ingest(_ data: Data) {
        installMonitor.feed(data)
        publishInstallPhase()
    }

    /// `claude_status` arrived: a logged-in account has nothing left to install.
    func noteClaudeLoggedIn(_ loggedIn: Bool?) {
        installMonitor.noteLoggedIn(loggedIn)
        publishInstallPhase()
    }

    /// 「重试安装」 / 「在终端中登录」: drop the previous failure and type `claude` again (queued until
    /// the session opens). The wrapper installs Claude Code first if it is still missing.
    func retryClaudeInstall() {
        installMonitor.reset()
        publishInstallPhase()
        run("claude")
    }

    private func publishInstallPhase() {
        if claudeInstall != installMonitor.phase { claudeInstall = installMonitor.phase }
    }

    private func ended(code: Int?) {
        guard let l = link else { return }
        link = nil
        l.tearDown()
        isLive = false
        let tail = code.map { "进程已退出（\($0)）" } ?? "会话已结束"
        view.feed(text: "\r\n\u{1b}[2m[\(tail)，按回车重新连接]\u{1b}[0m\r\n")
    }

    func close() {
        attempt += 1
        let l = link
        link = nil
        l?.tearDown()
        isLive = false
        connecting = false
        pendingInput = nil
        installMonitor.reset()
        publishInstallPhase()
    }

    /// Directory picker: change the live shell's directory (or open there).
    func changeDirectory(_ guestPath: String) {
        let home = guestPath == "~"
        cwd = home ? nil : guestPath
        if isLive {
            let quoted = "'" + guestPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
            write(.data(Data((home ? "cd\r" : "cd \(quoted)\r").utf8)))
        } else {
            ensureOpen(cwd: cwd)
        }
    }

    /// Only through the live link's own writer: after close nothing reaches the (possibly reused) fd.
    private func write(_ frame: PTYFrame) {
        guard let l = link else { return }
        l.writer.write(frame.encoded()) { [weak self, weak l] in
            DispatchQueue.main.async {
                guard let self, let l, self.link === l else { return }
                self.ended(code: nil) // peer gone: show it instead of typing into the void
            }
        }
    }

    // MARK: TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if !isLive {
            if data.contains(13) { ensureOpen(cwd: cwd) }
            return
        }
        write(.data(Data(data)))
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        size = (newCols, newRows)
        if isLive { write(.resize(cols: newCols, rows: newRows)) }
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func bell(source: TerminalView) { NSSound.beep() }

    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        // Links from guest output open inside the guest browser (keeps the session on the account's IP).
        let url = request.link
        guard URLPolicy.isWebURL(url), let runtime else { return }
        runtime.guest.send(.openURL(url))
        AppModel.shared?.showGuestBrowser(for: runtime)
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}

    /// OSC 52 from guest programs: only into the host pasteboard while this terminal is in front.
    func clipboardCopy(source: TerminalView, content: Data) {
        guard NSApp.isActive, source.window?.isKeyWindow == true, runtime?.clipboardSyncEnabled == true,
              content.count <= GuestProtocol.clipboardMax, let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Guests never read the host pasteboard via OSC 52; paste goes through ⌘V explicitly.
    func clipboardRead(source: TerminalView) -> Data? { nil }

    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
    func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { nil }
    func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
    func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
    func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
}

import AppKit
import CCHCore
import Foundation
import SwiftTerm
import Virtualization

/// The built-in terminal tab: SwiftTerm ↔ vsock 1025 PTY frames. One live session per account;
/// the view persists across tab switches.
@MainActor
final class TerminalSession: NSObject, ObservableObject, TerminalViewDelegate {
    @Published private(set) var isLive = false
    @Published private(set) var connecting = false
    @Published var cwd: String?

    /// Same color as the terminal tab's chrome (Tabs.swift `Color(hex: 0x13161D)`, sRGB) so no seam shows.
    static let background = NSColor(srgbRed: 0x13 / 255.0, green: 0x16 / 255.0, blue: 0x1D / 255.0, alpha: 1)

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
    /// The picker's `cd` awaiting the shell's directory report.
    private var pendingCwd: (path: String, confirmed: ((Bool) -> Void)?)?
    /// Typed into the next session once it opens. Internal for tests.
    private(set) var pendingInput: Data?
    #if DEBUG
    private var previewSeeded = false
    #endif

    lazy var view: TerminalView = {
        let v = TerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 560),
                             font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular))
        v.terminalDelegate = self
        v.optionAsMetaKey = true
        v.nativeBackgroundColor = TerminalSession.background
        v.nativeForegroundColor = NSColor(calibratedWhite: 0.9, alpha: 1)
        return v
    }()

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
                guard runtime.lifecycleRefusal == nil, runtime.vm === vm else { conn.close(); return }
                let cwd = self.availableCwd(cwd, in: runtime)
                self.cwd = cwd
                self.adopt(fd: conn.fileDescriptor, owner: conn, release: { conn.close() }, cwd: cwd)
            }
        }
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
    func adopt(fd: Int32, owner: AnyObject?, release: @escaping () -> Void, cwd: String?) {
        link?.tearDown() // never two live connections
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
        write(.open(cols: size.cols, rows: size.rows, cwd: cwd, cmd: []))
        if let pending = pendingInput {
            pendingInput = nil
            write(.data(pending)) // the PTY buffers it until the shell reads its first line
        }
    }

    /// Bytes from link `generation`'s reader; `nil` is EOF or a read error. Stale links are ignored.
    private func received(_ data: Data?, generation gen: Int) {
        guard self.link?.generation == gen else { return }
        guard let data else { return ended(code: nil) }
        do {
            for f in try self.decoder.feed(data) { self.handle(f) }
        } catch {
            ended(code: nil)
        }
    }

    /// Tests simulate a vsock connection that has yet to complete.
    func markConnectingForTests() { connecting = true }

    /// Queue the first login command only before a PTY connection exists or begins (#17).
    /// Ctrl-U clears the fresh shell prompt before the command is entered.
    func queueCommandForNewSession(_ command: String) -> Bool {
        guard !isLive, !connecting, runtime?.lifecycleRefusal == nil else { return false }
        pendingInput = Data(("\u{15}" + command + "\r").utf8)
        return true
    }

    private func handle(_ f: PTYFrame) {
        switch f.kind {
        case .data: view.feed(byteArray: ArraySlice(f.payload))
        case .exit: ended(code: f.exitCode)
        case .error: view.feed(text: "\r\n\u{1b}[31m\(f.errorMessage ?? "error")\u{1b}[0m\r\n"); ended(code: nil)
        default: break
        }
    }

    private func ended(code: Int?) {
        guard let l = link else { return }
        link = nil
        l.tearDown()
        isLive = false
        pendingCwd = nil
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
        pendingCwd = nil
    }

    /// Directory picker: change the live shell's directory (or open there). In a live shell the label
    /// moves only once the shell reports (OSC 7) that it is in `guestPath`; `confirmed` gets the outcome.
    func changeDirectory(_ guestPath: String, confirmed: ((Bool) -> Void)? = nil) {
        pendingCwd = nil
        if !isLive {
            cwd = guestPath == "~" ? nil : guestPath
            return ensureOpen(cwd: cwd)
        }
        if guestPath == "~" {
            cwd = nil
            return write(.data(Data("cd\r".utf8)))
        }
        pendingCwd = (guestPath, confirmed)
        let quoted = "'" + guestPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        write(.data(Data("cd \(quoted); printf '\\033]7;%s\\007' \"$PWD\"\r".utf8)))
    }

    /// Only through the live link's own writer: after close nothing reaches the (possibly reused) fd.
    private func write(_ frame: PTYFrame) {
        guard runtime?.lifecycleRefusal == nil else { return }
        guard let l = link else { return }
        let gen = l.generation
        l.writer.write(frame.encoded()) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.link?.generation == gen else { return }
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
    /// Only the report the directory picker asked for counts; anything else a guest program prints is ignored.
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let pending = pendingCwd else { return }
        pendingCwd = nil
        let ok = directory == pending.path
        if ok { cwd = pending.path }
        pending.confirmed?(ok)
    }
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func bell(source: TerminalView) { NSSound.beep() }

    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        // Links from guest output open inside the guest browser (keeps the session on the account's IP).
        let url = request.link
        guard URLPolicy.isWebURL(url), let runtime, runtime.lifecycleRefusal == nil else { return }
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

import AppKit
import CCHCore
import Darwin
import Foundation
import SwiftTerm
import SwiftUI
import XCTest
@testable import CCHouseKit

/// Regression for the 「终端」 tab showing only a white cursor: the read FileHandle lived in a local
/// variable of `adopt`, ARC released it on return and no PTY byte ever reached SwiftTerm.
/// Real socketpair, real SerialFDWriter, real SwiftTerm view; the test plays the guest PTY server.
@MainActor
final class TerminalSessionTests: XCTestCase {
    private var session: TerminalSession!
    private var ours: Int32 = -1   // adopted by the session
    private var peer: Int32 = -1   // the "guest PTY server"
    private var peerDecoder = PTYFrameDecoder()
    private var peerEOF = false
    private var released = 0

    /// Called at the top of each test (XCTest's setUp is nonisolated; the session is main-actor).
    private func start() {
        var sv: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        ours = sv[0]; peer = sv[1]
        _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) | O_NONBLOCK)
        var one: Int32 = 1
        _ = setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(ours, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        session = TerminalSession(runtime: nil)
        released = 0
        peerEOF = false
        peerDecoder = PTYFrameDecoder()
        addTeardownBlock { @MainActor [weak self] in self?.finish() }
    }

    private func finish() {
        session?.close()
        session = nil
        if ours >= 0 { Darwin.close(ours); ours = -1 }
        if peer >= 0 { Darwin.close(peer); peer = -1 }
    }

    // MARK: helpers

    private func adopt(cwd: String? = "/mnt/share/proj", launch: TerminalSession.Launch? = nil) {
        let fd = ours
        session.adopt(fd: fd, owner: nil, release: { [weak self] in
            self?.released += 1
            Darwin.close(fd)
            self?.ours = -1
        }, cwd: cwd, launch: launch)
    }

    @discardableResult
    private func spin(_ timeout: TimeInterval = 3, until cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return cond()
    }

    /// Frames the session has written to the peer so far (non-blocking).
    private func drainPeer() -> [PTYFrame] {
        var out: [PTYFrame] = []
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(peer, &buf, buf.count)
            if n > 0 { out += (try? peerDecoder.feed(Data(buf[0..<n]))) ?? [] ; continue }
            if n == 0 { peerEOF = true }
            break
        }
        return out
    }

    private func waitFrames(_ count: Int) -> [PTYFrame] {
        var got: [PTYFrame] = []
        spin { got += drainPeer(); return got.count >= count }
        return got
    }

    private func serve(_ frame: PTYFrame) {
        let d = frame.encoded()
        let n = d.withUnsafeBytes { write(peer, $0.baseAddress!, d.count) }
        XCTAssertEqual(n, d.count)
    }

    private var screen: String {
        session.view.terminalStateSnapshot().visibleRows.map(\.text).joined(separator: "\n")
    }

    // MARK: tests

    func testPromptArrivesAfterAdoptReturns() {
        start()
        adopt()
        XCTAssertTrue(session.isLive)
        let open = waitFrames(1)
        XCTAssertEqual(open.first?.kind, .open)
        let obj = open.first.flatMap { try? JSONSerialization.jsonObject(with: $0.payload) as? [String: Any] }
        XCTAssertEqual(obj?["cwd"] as? String, "/mnt/share/proj")

        // `adopt` has long returned; the reader must still be alive.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        serve(.data(Data("alex@cc01:~$ ".utf8)))
        XCTAssertTrue(spin { screen.contains("alex@cc01:~$") }, "PTY bytes never reached the terminal: \(screen)")

        // A prompt split across two reads still renders.
        serve(PTYFrame(.data, Data("second-".utf8)))
        serve(PTYFrame(.data, Data("line".utf8)))
        XCTAssertTrue(spin { screen.contains("second-line") })
    }

    func testFirstPaintBeforeMount() throws { try checkFirstPaint(.beforeMount) }
    func testFirstPaintAtZeroSize() throws { try checkFirstPaint(.zeroSize) }
    func testFirstPaintOnRemount() throws { try checkFirstPaint(.remount) }
    func testFirstPaintInBackgroundWindow() throws { try checkFirstPaint(.background) }

    private enum Arrival { case beforeMount, zeroSize, remount, background }

    /// Keep the window fully occluded without taking focus. Only the synthetic prompt is
    /// bright green, so a visible caret or a nonempty terminal buffer cannot pass for a draw.
    private func checkFirstPaint(_ arrival: Arrival) throws {
        start()
        _ = NSApplication.shared
        let bounds = session.view.bounds
        let window = NSWindow(contentRect: bounds.offsetBy(dx: -10_000, dy: -10_000),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        defer { window.orderOut(nil); window.close() }
        let root = try XCTUnwrap(window.contentView)
        let host = NSView(frame: arrival == .zeroSize ? .zero : bounds)
        root.addSubview(host)
        window.orderBack(nil)
        if arrival != .beforeMount {
            session.mount(in: host)
            host.layoutSubtreeIfNeeded()
        }
        adopt()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(waitFrames(1).first?.kind, .open)
        let view = session.view
        if arrival == .zeroSize { XCTAssertTrue(view.bounds.isEmpty) }
        if arrival == .remount { host.removeFromSuperview() }
        if arrival == .background {
            // A control sequence can precede the first printable output by an entire read.
            serve(.data(Data("\u{1b}[?2004h".utf8)))
            XCTAssertTrue(spin { view.terminalStateSnapshot().bracketedPasteMode })
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertFalse(window.occlusionState.contains(.visible))
        let prompt = "ready$"
        serve(.data(Data("\u{1b}[38;2;0;255;0m\(prompt) \u{1b}[0m".utf8)))
        XCTAssertTrue(spin { screen.contains(prompt) }, "did not receive the prompt")
        switch arrival {
        case .beforeMount: session.mount(in: host)
        case .zeroSize: host.frame = bounds
        case .remount:
            let next = NSView(frame: bounds)
            root.addSubview(next)
            session.mount(in: next)
        case .background: break
        }
        root.layoutSubtreeIfNeeded()
        XCTAssertTrue(view === session.view && view.window === window)
        XCTAssertEqual(view.bounds.size, bounds.size)
        XCTAssertTrue(screen.contains(prompt), "layout lost the received prompt")
        flushWrites(session)
        XCTAssertTrue(drainPeer().allSatisfy { $0.kind == .resize })
        let grid = view.terminalDimensions
        // Wait for the rendered cursor, not the parser's cursor. Then ask AppKit to
        // paint the snapshot once, even on failure, to distinguish a stale snapshot.
        spin(1) { view.caretFrame.minX > 20 }
        let line = NSRect(x: 0, y: view.bounds.maxY - 28, width: 90, height: 28)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: line))
        view.cacheDisplay(in: line, to: bitmap)
        // Antialiasing and display color conversion change the number of pure green
        // pixels. Require green strokes in every prompt cell, measured in square points.
        let scale = CGFloat(bitmap.pixelsWide) / line.width
        let cell = view.caretFrame.width * scale
        guard cell >= 1 else { return XCTFail("missing terminal cell width") }
        var ink = [CGFloat](repeating: 0, count: prompt.count)
        for x in 0..<bitmap.pixelsWide {
            let column = Int((CGFloat(x) + 0.5) / cell)
            guard column < ink.count else { break }
            for y in 0..<bitmap.pixelsHigh {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let green = c.greenComponent - max(c.redComponent, c.blueComponent)
                if green * c.alphaComponent > 0.25 { ink[column] += 1 / (scale * scale) }
            }
        }
        XCTAssertTrue(ink.allSatisfy { $0 >= 3 }, "prompt received but not painted, ink \(ink), scale \(scale), frames \(view.diagnostics.frames), draws \(view.diagnostics.renders)")
        XCTAssertTrue(view.suspendsRenderingWhenNotVisible)
        XCTAssertEqual(view.terminalDimensions, grid)
        flushWrites(session)
        XCTAssertTrue(drainPeer().isEmpty, "painting must not write to the PTY")
    }

    func testKeystrokesAndResizeReachThePeer() {
        start()
        adopt()
        _ = waitFrames(1)
        session.send(source: session.view, data: ArraySlice(Array("ls\r".utf8)))
        session.sizeChanged(source: session.view, newCols: 100, newRows: 30)
        // #549: a live shell is never typed into; the picker hands the quoted command back instead.
        XCTAssertEqual(session.requestChangeDirectory("/mnt/share/it's"), .copyCommand("cd '/mnt/share/it'\\''s'"))
        let frames = waitFrames(2)
        XCTAssertEqual(frames.map(\.kind), [.data, .resize])
        XCTAssertEqual(frames.first?.payload, Data("ls\r".utf8))
        flushWrites(session)
        XCTAssertTrue(drainPeer().isEmpty, "no cd line may reach a live shell")
        XCTAssertEqual(session.cwd, nil)
    }

    private func openFields(_ frame: PTYFrame?) -> [String: Any]? {
        frame.flatMap { try? JSONSerialization.jsonObject(with: $0.payload) as? [String: Any] }
    }

    /// #549 「在终端中登录」: the built-in Claude starts through the OPEN frame's fixed command, with no
    /// Ctrl-U, typed `claude` or Enter; the request is consumed by exactly one connection.
    func testClaudeLaunchUsesOpenCommandOnceAndTypesNothing() {
        start()
        XCTAssertTrue(session.startClaudeInNewSession())
        XCTAssertEqual(session.pendingLaunch, .claude)
        adopt()
        let frames = waitFrames(1)
        XCTAssertEqual(frames.map(\.kind), [.open])
        XCTAssertEqual(openFields(frames.first)?["cmd"] as? [String], ["/usr/local/bin/claude"])
        XCTAssertNil(session.pendingLaunch)
        XCTAssertEqual(session.launch, .claude)
        XCTAssertFalse(session.startClaudeInNewSession(), "a live session never gets another launch")
        flushWrites(session)
        XCTAssertTrue(drainPeer().isEmpty, "nothing is typed after OPEN")
    }

    /// A plain connection (first open, 「新开终端」, reconnect) asks for the login shell: empty `cmd`.
    func testShellConnectionSendsEmptyCommand() {
        start()
        adopt()
        XCTAssertEqual(openFields(waitFrames(1).first)?["cmd"] as? [String], [])
        XCTAssertEqual(session.launch, .shell)
    }

    func testCloseDropsPendingLaunch() {
        start()
        XCTAssertTrue(session.startClaudeInNewSession())
        session.close()
        XCTAssertNil(session.pendingLaunch)
    }

    /// The guest refuses to spawn (ERROR before any output): a start failure with its reason, kept
    /// apart from a normal exit; Enter does not turn it into a shell.
    func testClaudeStartFailureIsDistinctFromExit() {
        start()
        adopt(launch: .claude)
        _ = waitFrames(1)
        serve(PTYFrame(.error, Data("{\"message\":\"PTY process could not start\"}".utf8)))
        XCTAssertTrue(spin { !session.isLive })
        XCTAssertEqual(session.ended, .startFailed(reason: "PTY process could not start"))
        XCTAssertEqual(TerminalSession.endedStatus(session.ended, launch: session.launch),
                       "Claude 未能启动：PTY process could not start")
        XCTAssertTrue(spin { screen.contains("新开终端") }, screen)
        XCTAssertTrue(session.needsExplicitNewSession)
    }

    func testClaudeExitShowsCodeAndWaitsForNewTerminal() {
        start()
        adopt(launch: .claude)
        _ = waitFrames(1)
        serve(.data(Data("bye\r\n".utf8)))
        serve(PTYFrame(.exit, Data("{\"code\":69}".utf8)))
        XCTAssertTrue(spin { !session.isLive })
        XCTAssertEqual(session.ended, .exited(code: 69))
        XCTAssertEqual(TerminalSession.endedStatus(session.ended, launch: .claude), "Claude 已退出（69）")
        XCTAssertTrue(spin { screen.contains("Claude 已退出（69）") }, screen)
        XCTAssertEqual(released, 1)
        // A stray Enter (e.g. buffered from the dying TUI) must not open a shell.
        session.send(source: session.view, data: [13])
        XCTAssertFalse(session.connecting)
        XCTAssertTrue(session.needsExplicitNewSession)
    }

    /// B1–B2 (#549): a program enables mouse + focus reporting and bracketed paste, the PTY ends and a
    /// new one is adopted. The new connection gets a fresh view; the old view's late keystrokes,
    /// focus/mouse reports, resizes, OSC 7 and link callbacks reach nothing.
    func testNewConnectionGetsFreshViewAndRejectsOldViewCallbacks() {
        start()
        adopt()
        _ = waitFrames(1)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        session.mount(in: container)
        let old = session.view
        XCTAssertTrue(old.superview === container)
        serve(.data(Data("old-screen \u{1b}[?1000h\u{1b}[?1006h\u{1b}[?1004h\u{1b}[?2004h".utf8)))
        XCTAssertTrue(spin { screen.contains("old-screen") })
        XCTAssertTrue(old.terminalStateSnapshot().bracketedPasteMode, "the program's modes are live in SwiftTerm")
        Darwin.close(peer); peer = -1
        XCTAssertTrue(spin { !session.isLive })
        XCTAssertTrue(session.view === old, "the ended view stays to show what happened")

        // Second PTY.
        var sv: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        let fd = sv[0]; peer = sv[1]; peerDecoder = PTYFrameDecoder(); peerEOF = false
        _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) | O_NONBLOCK)
        session.cwd = "/mnt/share/proj"
        session.adopt(fd: fd, owner: nil, release: { Darwin.close(fd) }, cwd: "/mnt/share/proj")
        XCTAssertEqual(waitFrames(1).map(\.kind), [.open])
        let fresh = session.view
        XCTAssertFalse(fresh === old, "a new PTY must not reuse the previous emulator")
        XCTAssertTrue(fresh.superview === container, "the fresh view swaps into the same place")
        XCTAssertNil(old.superview)
        XCTAssertNil(old.terminalDelegate)
        XCTAssertEqual(fresh.font, old.font)
        XCTAssertFalse(fresh.terminalStateSnapshot().bracketedPasteMode, "the new emulator starts with default modes")
        XCTAssertFalse(screen.contains("old-screen"), "old screen must not mix into the new session")

        // Late callbacks from the retired view.
        session.send(source: old, data: ArraySlice(Array("\u{1b}[I\u{1b}[<0;3;4M\r".utf8)))
        session.sizeChanged(source: old, newCols: 20, newRows: 5)
        session.hostCurrentDirectoryUpdate(source: old, directory: "file://h/tmp/old")
        flushWrites(session)
        XCTAssertTrue(drainPeer().isEmpty, "the new shell received input from the retired view")
        XCTAssertEqual(session.cwd, "/mnt/share/proj")

        // The fresh view's own input goes through.
        session.send(source: fresh, data: ArraySlice(Array("pwd\r".utf8)))
        XCTAssertEqual(waitFrames(1).first?.payload, Data("pwd\r".utf8))
    }

    /// P1 (#549): the first dial fails or is cancelled before any PTY existed, while the user is composing
    /// with an IME in the on-screen view. That view must lose its delegate and composition and be
    /// replaced by the next PTY, so neither its later insertText nor a late delegate Enter reaches it.
    func testFailedFirstDialRetiresTheComposingView() {
        assertComposingViewRetired { session in
            session.recordConnectFailureForTests("refused")
            session.openNewShell()
        }
    }

    func testCancelledFirstDialRetiresTheComposingView() {
        assertComposingViewRetired { session in
            session.markConnectingForTests()
            session.close()
        }
    }

    private func assertComposingViewRetired(_ endDial: (TerminalSession) -> Void,
                                            file: StaticString = #filePath, line: UInt = #line) {
        start()
        let old = session.view
        old.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                          replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(old.hasMarkedText(), file: file, line: line)
        endDial(session)
        XCTAssertNil(old.terminalDelegate, "the dial's view keeps no delegate", file: file, line: line)
        XCTAssertFalse(old.hasMarkedText(), "IME composition is dropped", file: file, line: line)

        adopt()
        XCTAssertEqual(waitFrames(1).map(\.kind), [.open], file: file, line: line)
        XCTAssertFalse(session.view === old, "the next PTY gets a new view", file: file, line: line)
        XCTAssertFalse(session.view.hasMarkedText(), file: file, line: line)

        let captured: TerminalViewDelegate = session
        old.insertText("你好", replacementRange: NSRange(location: NSNotFound, length: 0))
        captured.send(source: old, data: [13])
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        flushWrites(session)
        XCTAssertTrue(drainPeer().isEmpty, "the new PTY received input from the dial's view", file: file, line: line)
    }

    /// P1 (#549): even a first dial that succeeds directly gets a fresh view. Keys typed into the
    /// placeholder while connecting sit in SwiftTerm's real `inputSender` queue and are delivered after
    /// adoption; they and any IME composition stay with the retired placeholder. Size and style carry over.
    func testFirstDirectConnectionRetiresThePlaceholderView() {
        start()
        let placeholder = session.view
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        session.mount(in: host)
        placeholder.frame = NSRect(x: 0, y: 0, width: 640, height: 380)
        let font = placeholder.font
        placeholder.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                                  replacementRange: NSRange(location: NSNotFound, length: 0))
        placeholder.send(data: [13]) // queued by the real input sender, delivered on a later main hop

        adopt()
        XCTAssertEqual(waitFrames(1).map(\.kind), [.open])
        let fresh = session.view
        XCTAssertFalse(fresh === placeholder, "the first PTY never reuses the placeholder view")
        XCTAssertNil(placeholder.terminalDelegate)
        XCTAssertFalse(placeholder.hasMarkedText())
        XCTAssertNil(placeholder.superview)
        XCTAssertTrue(fresh.superview === host, "the fresh view swaps in place")
        XCTAssertEqual(fresh.frame.size, placeholder.frame.size)
        XCTAssertEqual(fresh.font, font)
        XCTAssertFalse(fresh.hasMarkedText())

        placeholder.insertText("你好", replacementRange: NSRange(location: NSNotFound, length: 0))
        fresh.send(data: [33])
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        flushWrites(session)
        XCTAssertEqual(drainPeer().filter { $0.kind == .data }.map { Array($0.payload) }, [[33]],
                       "only the fresh view's input reaches the PTY")
    }

    func testNewShellOpensAtMountedGridAfterResizingEndedView() throws {
        start()
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 580))
        session.mount(in: host)
        host.layoutSubtreeIfNeeded()
        adopt()
        _ = waitFrames(1)
        let ended = session.view
        let original = ended.terminalDimensions
        serve(PTYFrame(.exit, Data(#"{"code":0}"#.utf8)))
        XCTAssertTrue(spin { !session.isLive })

        host.setFrameSize(NSSize(width: 676, height: 422))
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(ended.terminalDelegate)
        session.openNewShell()
        let next = FakePTY()
        next.attach(session)
        host.layoutSubtreeIfNeeded()
        flushWrites(session)
        next.drain()

        let grid = session.view.terminalDimensions
        XCTAssertLessThan(grid.cols, original.cols)
        XCTAssertLessThan(grid.rows, original.rows)
        XCTAssertEqual(next.frames.first?.kind, .open)
        let open = try XCTUnwrap(openFields(next.frames.first))
        XCTAssertEqual(open["cols"] as? Int, grid.cols)
        XCTAssertEqual(open["rows"] as? Int, grid.rows)
    }

    /// Tab switches with a live connection keep the same view and screen (no rebuild).
    func testLiveConnectionKeepsItsViewAcrossRemounts() {
        start()
        adopt()
        _ = waitFrames(1)
        let first = NSView(), second = NSView()
        session.mount(in: first)
        let v = session.view
        serve(.data(Data("kept-screen".utf8)))
        XCTAssertTrue(spin { screen.contains("kept-screen") })
        session.mount(in: second)
        session.mount(in: first)
        XCTAssertTrue(session.view === v)
        XCTAssertTrue(v.superview === first)
        XCTAssertTrue(screen.contains("kept-screen"))
    }

    /// Review blocker (#549): between the end of a connection and the next adopt, the ended view keeps
    /// showing its screen but has no rights: no Enter reconnect, no size, no link, no OSC 7, no OSC 52.
    /// Callbacks SwiftTerm queued while it still had a delegate are refused as well.
    func testEndedViewLosesAllCallbackRightsUntilExplicitNewTerminal() {
        start()
        adopt()
        _ = waitFrames(1)
        session.sizeChanged(source: session.view, newCols: 90, newRows: 20)
        _ = waitFrames(1)
        let ended = session.view
        Darwin.close(peer); peer = -1
        XCTAssertTrue(spin { !session.isLive })
        XCTAssertNil(ended.terminalDelegate, "the ended view's delegate is revoked at once")
        // Delivered through a delegate reference captured before the revocation.
        let captured: TerminalViewDelegate = session
        captured.send(source: ended, data: [13])
        captured.sizeChanged(source: ended, newCols: 10, newRows: 4)
        captured.hostCurrentDirectoryUpdate(source: ended, directory: "/tmp/elsewhere")
        captured.requestOpenLink(source: ended, request: TerminalLinkRequest(link: "https://example.com", params: [:], isExplicit: false))
        XCTAssertFalse(session.connecting, "Enter on an ended view must not dial")
        XCTAssertEqual(session.cwd, nil)
        XCTAssertTrue(session.needsExplicitNewSession)
        XCTAssertTrue(screen.contains("新开终端"), screen)

        // The next connection (what 「新开终端」 dials) opens at the last live size, not the stale one.
        var sv: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        let fd = sv[0]; peer = sv[1]; peerDecoder = PTYFrameDecoder(); peerEOF = false
        _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) | O_NONBLOCK)
        session.adopt(fd: fd, owner: nil, release: { Darwin.close(fd) }, cwd: nil)
        let open = openFields(waitFrames(1).first)
        XCTAssertEqual(open?["cols"] as? Int, 90)
        XCTAssertEqual(open?["rows"] as? Int, 20)
        XCTAssertNil(session.ended)
    }

    /// Review blocker (#549): after any end (Claude exit, shell EOF, failed dial) the directory menu
    /// does not dial a shell; only the explicit 「新开终端」 does.
    func testDirectoryMenuAfterEndRequiresNewTerminal() {
        start()
        adopt(launch: .claude)
        _ = waitFrames(1)
        serve(PTYFrame(.exit, Data("{\"code\":0}".utf8)))
        XCTAssertTrue(spin { !session.isLive })
        XCTAssertEqual(session.requestChangeDirectory("/mnt/share/other"), .needsNewTerminal)
        XCTAssertFalse(session.connecting)
        XCTAssertNil(session.cwd)

        session.close() // VM restart: a fresh start opens automatically again
        session.recordConnectFailureForTests("refused")
        XCTAssertEqual(session.ended, .connectFailed)
        XCTAssertTrue(session.needsExplicitNewSession, "a failed dial must not be retried as a shell by a tab switch")
        XCTAssertEqual(session.requestChangeDirectory("/mnt/share/other"), .needsNewTerminal)
        XCTAssertTrue(screen.contains("新开终端"), screen)
    }

    /// Review (#549): picking 「~」 remembers home, so the next connection is not sent to the default project.
    func testPickingHomeIsRememberedForTheNextConnection() {
        start()
        session.cwd = "/mnt/share/proj"
        XCTAssertEqual(session.requestChangeDirectory("~"), .opened)
        XCTAssertNil(session.cwd)
        XCTAssertTrue(session.cwdIsHome)
        session.cwd = "/mnt/share/proj"
        XCTAssertFalse(session.cwdIsHome)
    }

    /// The ended view's leftover input modes are switched off so its Enter stays a plain CR.
    func testEndedViewDropsLeftoverInputModes() {
        start()
        adopt()
        _ = waitFrames(1)
        serve(.data(Data("\u{1b}[?1000h\u{1b}[?1004h\u{1b}[?2004h".utf8)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        serve(PTYFrame(.exit, Data("{\"code\":0}".utf8)))
        XCTAssertTrue(spin { !session.isLive })
        XCTAssertTrue(spin { !session.view.terminalStateSnapshot().bracketedPasteMode })
    }

    func testCloseReleasesOnceAndNeverWritesAgain() {
        start()
        adopt()
        _ = waitFrames(1)
        session.close()
        XCTAssertFalse(session.isLive)
        XCTAssertEqual(released, 1)
        XCTAssertTrue(spin { _ = drainPeer(); return peerEOF }, "peer should see the session shut down")

        // Anything after close: no crash, no bytes, no second release.
        session.send(source: session.view, data: ArraySlice(Array("rm -rf x\r".utf8)))
        session.sizeChanged(source: session.view, newCols: 80, newRows: 24)
        XCTAssertEqual(session.requestChangeDirectory("/tmp"), .opened)
        session.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(drainPeer().isEmpty)
        XCTAssertEqual(released, 1)
        XCTAssertFalse(session.isLive)
    }

    func testServerEOFEndsTheSessionOnce() {
        start()
        adopt()
        _ = waitFrames(1)
        Darwin.close(peer); peer = -1
        XCTAssertTrue(spin { !session.isLive })
        XCTAssertTrue(spin { screen.contains("会话已结束") }, screen)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(released, 1)
        session.send(source: session.view, data: ArraySlice(Array("x".utf8))) // no crash on a dead link
    }

    func testExitFrameShowsCodeAndReleases() {
        start()
        adopt()
        _ = waitFrames(1)
        serve(PTYFrame(.exit, Data("{\"code\":3}".utf8)))
        XCTAssertTrue(spin { !session.isLive })
        XCTAssertTrue(spin { screen.contains("进程已退出（3）") }, screen)
        XCTAssertEqual(released, 1)
    }

    func testReadoptTearsDownThePreviousLink() {
        start()
        adopt()
        _ = waitFrames(1)
        var sv: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        defer { Darwin.close(sv[1]) }
        var released2 = 0
        session.adopt(fd: sv[0], owner: nil, release: { released2 += 1; Darwin.close(sv[0]) }, cwd: nil)
        XCTAssertEqual(released, 1, "the first connection must be released, never leaked or double-read")
        XCTAssertTrue(spin { _ = drainPeer(); return peerEOF })
        session.close()
        XCTAssertEqual(released2, 1)
    }

    /// Quit / account stop with a live terminal whose guest stopped reading (full socket buffer, a
    /// write blocked in the kernel): close() must still return at once, never wedge the main thread.
    func testCloseWithStalledPeerReturnsPromptly() {
        start()
        adopt()
        _ = waitFrames(1)
        let chunk = ArraySlice([UInt8](repeating: 0x61, count: 64 * 1024))
        for _ in 0..<64 { session.send(source: session.view, data: chunk) } // 4 MiB, peer never reads
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let t0 = Date()
        session.close()
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0, "close() blocked behind a stalled write")
        XCTAssertEqual(released, 1)
        XCTAssertFalse(session.isLive)
    }

    /// The SIGTERM hang pinned a core: a readability handler re-fired on EOF because it only cleared
    /// itself in a main-queue hop while main was busy. Guest EOF with main blocked must stay idle.
    func testPeerEOFWhileMainIsBusyDoesNotSpin() {
        start()
        adopt()
        _ = waitFrames(1)
        Darwin.close(peer); peer = -1
        let before = cpuSeconds()
        Thread.sleep(forTimeInterval: 0.6) // main busy: no run-loop turn, no main-queue drain
        let burned = cpuSeconds() - before
        XCTAssertLessThan(burned, 0.2, "EOF flood while main was blocked (\(burned) s CPU)")
        XCTAssertTrue(spin { !session.isLive })
        XCTAssertEqual(released, 1)
    }

    /// #111 review: a live session that loses its last reference (no close()) must still tear its
    /// link down in order and release the fd exactly once — never leak it or skip the drain.
    func testDeallocatingLiveSessionReleasesOnce() {
        start()
        adopt()
        _ = waitFrames(1)
        let fd = ours
        weak var gone: TerminalSession?
        gone = session
        session = nil
        XCTAssertNil(gone, "the session itself must not leak")
        XCTAssertTrue(spin { released == 1 }, "deinit skipped teardown: released \(released)×")
        XCTAssertEqual(fcntl(fd, F_GETFD), -1, "fd still open after the session went away")
        XCTAssertTrue(spin { _ = drainPeer(); return peerEOF }, "peer should see the session shut down")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(released, 1)
    }

    /// Stands in for the VZ connection that owns the fd; records when it goes away.
    private final class Owner: @unchecked Sendable {
        let onDeinit: @Sendable () -> Void
        init(onDeinit: @escaping @Sendable () -> Void) { self.onDeinit = onDeinit }
        deinit { onDeinit() }
    }

    private final class Flags: @unchecked Sendable {
        private let lock = NSLock()
        private var _ownerGone = false
        private var _ownerGoneAtRelease: Bool?
        private var _released = 0
        var ownerGone: Bool { lock.withLock { _ownerGone } }
        var ownerGoneAtRelease: Bool? { lock.withLock { _ownerGoneAtRelease } }
        var released: Int { lock.withLock { _released } }
        func ownerDied() { lock.withLock { _ownerGone = true } }
        func release() { lock.withLock { _ownerGoneAtRelease = _ownerGone; _released += 1 } }
    }

    private final class Box: @unchecked Sendable { var value: AnyObject? }

    /// #111 review round 2: the last session reference drops off main, so the link's teardown is
    /// queued to main. The fd's owner (the VZ connection) must stay alive until that teardown has
    /// cancelled the reader, drained the writer and run `release` — never die on the background
    /// thread first and close the fd under a live reader.
    func testOwnerOutlivesTeardownWhenSessionDropsOffMain() {
        var sv: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        let fd = sv[0]
        defer { Darwin.close(sv[1]) }
        let flags = Flags()
        var s: TerminalSession? = TerminalSession(runtime: nil)
        s?.adopt(fd: fd, owner: Owner(onDeinit: { flags.ownerDied() }),
                 release: { flags.release(); Darwin.close(fd) }, cwd: nil)
        let box = Box()
        box.value = s
        s = nil
        let dropped = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { box.value = nil; dropped.signal() } // last reference, off main
        XCTAssertEqual(dropped.wait(timeout: .now() + 5), .success)
        // Main has not run the queued teardown yet.
        XCTAssertEqual(flags.released, 0)
        XCTAssertFalse(flags.ownerGone, "owner died before the queued teardown released the fd")
        XCTAssertTrue(spin { flags.released == 1 && flags.ownerGone })
        XCTAssertEqual(flags.ownerGoneAtRelease, false, "owner must be alive while release runs")
        XCTAssertEqual(fcntl(fd, F_GETFD), -1)
        XCTAssertEqual(flags.released, 1)
    }

    /// #111: the peer floods DATA frames from another thread while main tears the link down at a
    /// random moment (close / re-adopt / peer EOF). The old FileHandle reader raised
    /// NSFileHandleOperationException (EBADF) from `availableData` when the fd was released under an
    /// in-flight readability handler. Every iteration must release exactly once and stay crash-free.
    func testTeardownRacingFloodedReadsReleasesOnceWithoutCrash() {
        session = TerminalSession(runtime: nil)
        addTeardownBlock { @MainActor [weak self] in self?.session?.close(); self?.session = nil }
        let iterations = Int(ProcessInfo.processInfo.environment["CCH_TERMINAL_STRESS"] ?? "") ?? 2_000
        let frame = PTYFrame(.data, Data(repeating: 0x61, count: 512)).encoded()
        var releases = 0
        for i in 0..<iterations {
            var sv: [Int32] = [0, 0]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
            let fd = sv[0], peerFD = sv[1]
            var one: Int32 = 1
            _ = setsockopt(peerFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var released = 0
            session.adopt(fd: fd, owner: nil, release: { released += 1; Darwin.close(fd) }, cwd: nil)
            let stop = DispatchSemaphore(value: 0)
            let flooding = DispatchGroup()
            flooding.enter()
            DispatchQueue.global().async {
                defer { flooding.leave() }
                while stop.wait(timeout: .now()) == .timedOut {
                    let n = frame.withUnsafeBytes { send(peerFD, $0.baseAddress!, $0.count, MSG_DONTWAIT) }
                    if n < 0, errno != EAGAIN, errno != EINTR { return }
                    var sink = [UInt8](repeating: 0, count: 4096) // swallow the OPEN frame / writes
                    _ = recv(peerFD, &sink, sink.count, MSG_DONTWAIT)
                }
            }
            usleep(useconds_t.random(in: 0...300))
            if i % 4 == 3 { RunLoop.main.run(until: Date()) } // let some reads reach main first
            switch i % 3 {
            case 0: session.close()
            case 1:
                var next: [Int32] = [0, 0]
                XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &next), 0)
                session.adopt(fd: next[0], owner: nil, release: { releases += 1; Darwin.close(next[0]) }, cwd: nil)
                Darwin.close(next[1])
                session.close()
            default:
                stop.signal(); flooding.wait()
                Darwin.close(peerFD)
                spin(2) { !session.isLive }
                session.close()
            }
            if i % 3 != 2 { stop.signal(); flooding.wait(); Darwin.close(peerFD) }
            XCTAssertEqual(released, 1, "iteration \(i): the fd must be released exactly once")
            XCTAssertFalse(session.isLive)
            if released != 1 { return }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05)) // drain stale main hops
        XCTAssertEqual(releases, (iterations + 1) / 3) // every re-adopted link released once
        XCTAssertFalse(session.isLive)
    }

    private func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }

    private func srgb(_ color: NSColor) -> RGB { RGB(color) }

    func testBackgroundMatchesTabChrome() {
        start()
        XCTAssertEqual(session.palette, .dark, "a fresh view keeps the charcoal canvas until the tab applies a theme")
        XCTAssertEqual(srgb(session.view.nativeBackgroundColor), RGB(0x13161D))
        XCTAssertEqual(TerminalChrome(palette: session.palette).canvas, session.palette.background.color)
    }

    /// #288: one call recolors canvas, text, caret, selection and all 16 ANSI colors, in place.
    func testApplyingAPaletteRecolorsTheLiveView() {
        start()
        let view = session.view
        session.apply(.solarizedLight)
        XCTAssertTrue(session.view === view, "recoloring keeps the view (and its scrollback)")
        XCTAssertEqual(srgb(view.nativeBackgroundColor), RGB(0xFDF6E3))
        XCTAssertEqual(srgb(view.nativeForegroundColor), RGB(0x586E75))
        XCTAssertEqual(srgb(view.caretColor), RGB(0x073642))
        XCTAssertEqual(srgb(view.selectedTextBackgroundColor), RGB(0xEEE8D5))
        let ansi = TerminalSession.ansiColors(.solarizedLight)
        XCTAssertEqual(ansi.count, 16, "SwiftTerm ignores a palette that is not exactly 16 colors")
        XCTAssertEqual(ansi.map { RGB(red: UInt8($0.red >> 8), green: UInt8($0.green >> 8), blue: UInt8($0.blue >> 8)) },
                       TerminalPalette.solarizedLight.ansi)
        XCTAssertEqual(ansi[0].red, 0x0707, "8-bit channels widen to the full 16-bit range")
    }

    func testReapplyingTheSamePaletteLeavesTheViewAlone() {
        start()
        session.apply(.light)
        let marker = NSColor.systemPink
        session.view.nativeBackgroundColor = marker
        session.apply(.light) // what every SwiftUI refresh does
        XCTAssertEqual(session.view.nativeBackgroundColor, marker, "an unchanged palette must not repaint the terminal")
        session.apply(.dark)
        XCTAssertEqual(srgb(session.view.nativeBackgroundColor), RGB(0x13161D))
    }
    // MARK: #17 「登录」 while the main terminal is in use

    private static let uxDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../docs/ux").standardizedFileURL

    /// A fake guest PTY server on one end of a socketpair; the session adopts the other end.
    @MainActor private final class FakePTY {
        private var ours: Int32
        private let peer: Int32
        private var decoder = PTYFrameDecoder()
        private(set) var frames: [PTYFrame] = []

        init() {
            var sv: [Int32] = [0, 0]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
            ours = sv[0]; peer = sv[1]
            _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) | O_NONBLOCK)
            var one: Int32 = 1
            _ = setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(ours, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        }

        /// The session owns `ours` from here on (this object may be released before it).
        func attach(_ session: TerminalSession, launch: TerminalSession.Launch? = nil) {
            let fd = ours
            ours = -1
            session.adopt(fd: fd, owner: nil, release: { Darwin.close(fd) }, cwd: nil, launch: launch)
        }

        func drain() {
            var buf = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = read(peer, &buf, buf.count)
                if n > 0 { frames += (try? decoder.feed(Data(buf[0..<n]))) ?? []; continue }
                break
            }
        }

        func serve(_ frame: PTYFrame) {
            let d = frame.encoded()
            let count = d.withUnsafeBytes { write(peer, $0.baseAddress!, d.count) }
            XCTAssertEqual(count, d.count)
        }

        var typed: [String] { frames.filter { $0.kind == .data }.map { String(decoding: $0.payload, as: UTF8.self) } }

        deinit {
            if ours >= 0 { Darwin.close(ours) }
            Darwin.close(peer)
        }
    }

    private func makeModel(network: NetworkMode = .offline) throws -> (AppModel, AccountRuntime, URL) {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch17-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let id = AccountID("cc01")!
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        try store.save(AccountConfig(id: id, displayName: "测试号", macAddress: "02:11:22:33:44:55",
                                     cpus: 2, memoryMiB: 2048, network: network, proxy: nil,
                                     createdAt: Date(), machineIdB64: "AAAA"))
        let model = try AppModel(paths: paths)
        model.tab = .overview
        return (model, try XCTUnwrap(model.runtime(id)), root)
    }

    private func dispose(_ model: AppModel, _ rt: AccountRuntime, _ root: URL) {
        rt.terminal.close()
        model.shutdownControl()
        try? FileManager.default.removeItem(at: root)
    }

    private func flushWrites(_ terminal: TerminalSession) {
        guard let link = terminal.link else { XCTFail("No open PTY"); return }
        let flushed = XCTestExpectation(description: "PTY writer flushed")
        link.writer.afterPendingWrites { flushed.fulfill() }
        XCTAssertEqual(XCTWaiter.wait(for: [flushed], timeout: 3), .completed)
    }

    private func assertLoginToast(_ expected: String?, model: AppModel, matrixRow: String,
                                  file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(model.toast?.message, expected, file: file, line: line)
        let url = Self.uxDir.appendingPathComponent("matrix/terminal-login.md")
        let matrix = try String(contentsOf: url, encoding: .utf8)
        let cell = expected.map { "「\($0)」" } ?? "—"
        XCTAssertTrue(matrix.split(separator: "\n").contains { $0.hasPrefix("| \(matrixRow) | \(cell) |") },
                      "Toast value must match the L2 matrix for \(matrixRow)", file: file, line: line)
    }

    /// Capture the existing terminal tab with the real toast overlay, after the action set it.
    private func verifyLoginShot(_ name: String, model: AppModel, runtime: AccountRuntime) throws {
        let host = NSHostingView(rootView: TerminalTabView(rt: runtime)
            .overlay(alignment: .top) { ToastView() }
            .environmentObject(model))
        let bounds = CGRect(x: 0, y: 0, width: 720, height: 280)
        let window = NSWindow(contentRect: bounds.offsetBy(dx: -10_000, dy: -10_000),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.frame = bounds
        try verifyLoginShot(name, host: host, terminal: runtime.terminal)
    }

    /// Renders a host already on screen offscreen and checks it draws a real, non-blank frame.
    private func verifyLoginShot(_ name: String, host: NSView, terminal: TerminalSession) throws {
        let bounds = host.bounds
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: bounds))
        host.cacheDisplay(in: bounds, to: rep)
        // The live terminal paints its canvas on its backing layer, which cacheDisplay leaves transparent:
        // composite the capture over that canvas color, as the window does on screen.
        let captured = rep
        let canvas = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: captured.pixelsWide,
                                                    pixelsHigh: captured.pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4,
                                                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                    bytesPerRow: 0, bitsPerPixel: 0))
        canvas.size = captured.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
        terminal.palette.background.nsColor.setFill()
        NSRect(origin: .zero, size: canvas.size).fill()
        captured.draw(in: NSRect(origin: .zero, size: canvas.size), from: .zero, operation: .sourceOver,
                      fraction: 1, respectFlipped: false, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        XCTAssertGreaterThanOrEqual(canvas.pixelsWide, Int(bounds.width), name)
        XCTAssertGreaterThanOrEqual(canvas.pixelsHigh, Int(bounds.height), name)
        let bytes = try XCTUnwrap(canvas.bitmapData)
        let pixels = UnsafeBufferPointer(start: bytes, count: canvas.bytesPerRow * canvas.pixelsHigh)
        let first = Array(pixels.prefix(4))
        let solid = (0..<canvas.pixelsHigh).allSatisfy { y in
            stride(from: y * canvas.bytesPerRow, to: y * canvas.bytesPerRow + canvas.pixelsWide * 4, by: 4)
                .allSatisfy { pixels[$0..<$0 + 4].elementsEqual(first) }
        }
        XCTAssertFalse(solid, "\(name): rendered a blank, single-color bitmap")
        // The PNG only proves encoding; it lives in a temporary directory removed after the test.
        let png = try XCTUnwrap(canvas.representation(using: .png, properties: [:]))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cchux-login-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try png.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
        XCTAssertEqual(try XCTUnwrap(NSBitmapImageRep(data: png)).pixelsWide, canvas.pixelsWide, name)
    }

    /// #233: a running account whose first login fell back to an idle shell. 概览「登录」 must not type
    /// into that session (#17); it switches to the terminal, focuses its input and says how to retry.
    func testLoginInTerminalDoesNotInjectIntoLiveSession() throws {
        let (model, rt, root) = try makeModel(network: .hostDirect)
        defer { dispose(model, rt, root) }
        rt.applyUIPreviewState(mode: .hostDirect, claude: ClaudeStatus(loggedIn: false))
        model.tab = .overview
        let main = FakePTY()
        main.attach(rt.terminal)
        let prompt = "cc01:~$ "
        main.serve(.data(Data("claude\r\nAPI Error: 403\r\n\(prompt)".utf8)))
        XCTAssertTrue(spin { rt.terminal.view.terminalStateSnapshot().visibleRows.contains { $0.text.contains(prompt) } })
        XCTAssertTrue(rt.terminal.isLive)
        XCTAssertEqual(rt.vmState, .running)

        // The real workspace: 概览 first, then whatever tab the login action selects.
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApp.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApp.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
        let bounds = CGRect(x: 0, y: 0, width: 720, height: 420)
        let host = NSHostingView(rootView: WorkspaceView(rt: rt)
            .overlay(alignment: .top) { ToastView() }
            .environmentObject(model))
        let window = NSWindow(contentRect: bounds.offsetBy(dx: -10_000, dy: -10_000),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertNil(rt.terminal.view.window, "概览 does not show the terminal")

        XCTAssertTrue(try pressButton("登录", in: host), "概览「登录」")
        XCTAssertTrue(spin { model.visibleTab == .terminal && window.firstResponder === rt.terminal.view },
                      "the terminal input is not focused after 登录")
        // A repeat login while 终端 is already on screen (e.g. from the new-account sheet) does not
        // remount the terminal, so the action itself must take the focus back from wherever it went.
        XCTAssertTrue(window.makeFirstResponder(nil))
        model.loginInTerminal(rt)
        flushWrites(rt.terminal)
        main.drain()
        XCTAssertEqual(main.frames.map(\.kind).filter { $0 != .resize }, [.open])
        XCTAssertTrue(main.typed.isEmpty, "loginInTerminal injected input into live terminal: \(main.typed)")
        XCTAssertTrue(rt.terminal.isLive, "the open terminal is kept as it is")
        XCTAssertNil(rt.terminal.pendingLaunch)
        XCTAssertEqual(model.selectedID, rt.id)
        XCTAssertTrue(spin { window.firstResponder === rt.terminal.view })
        try assertLoginToast("回到命令提示符后输入 claude", model: model,
                             matrixRow: "点击「登录」，普通 Shell 已连接（空闲或正在执行任务）")
        try verifyLoginShot("terminal-login-active", host: host, terminal: rt.terminal)

        // Typing the retry by hand is what reaches the shell.
        rt.terminal.send(source: rt.terminal.view, data: ArraySlice("claude\r".utf8))
        flushWrites(rt.terminal)
        main.drain()
        XCTAssertEqual(main.typed, ["claude\r"])
    }

    /// Presses a SwiftUI button found by its accessibility label, as an assistive client would.
    private func pressButton(_ label: String, in host: NSView) throws -> Bool {
        var found: [AnyObject] = []
        func visit(_ node: AnyObject, depth: Int) {
            guard depth < 40 else { return }
            if node.accessibilityRole?() == .button, (node.accessibilityLabel?() ?? node.accessibilityTitle?()) == label {
                found.append(node)
            }
            for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject, depth: depth + 1) }
        }
        visit(host, depth: 0)
        XCTAssertEqual(found.count, 1, "expected exactly one \(label) button")
        let button = try XCTUnwrap(found.first, label)
        return button.accessibilityPerformPress?() ?? false
    }

    func testLoginInTerminalDoesNotQueueIntoConnectingSession() throws {
        let (model, rt, root) = try makeModel()
        defer { dispose(model, rt, root) }
        rt.terminal.markConnectingForTests()

        model.loginInTerminal(rt)
        XCTAssertTrue(rt.terminal.connecting)
        XCTAssertNil(rt.terminal.pendingLaunch)
        XCTAssertEqual(model.tab, .terminal)
        try assertLoginToast("回到命令提示符后输入 claude", model: model,
                             matrixRow: "点击「登录」，普通 Shell 正在连接")
        let main = FakePTY()
        main.attach(rt.terminal)
        flushWrites(rt.terminal)
        main.drain()
        XCTAssertEqual(main.frames.map(\.kind), [.open])
    }

    func testLoginInTerminalReturnsToLiveBuiltInClaudeWithoutTyping() throws {
        let (model, rt, root) = try makeModel()
        defer { dispose(model, rt, root) }
        let main = FakePTY()
        main.attach(rt.terminal, launch: .claude)

        model.loginInTerminal(rt)
        XCTAssertEqual(model.tab, .terminal)
        XCTAssertNil(rt.terminal.pendingLaunch)
        try assertLoginToast("请在当前 Claude 会话中继续登录", model: model,
                             matrixRow: "点击「登录」，内置 Claude 已连接")
        try verifyLoginShot("terminal-login-claude", model: model, runtime: rt)
        flushWrites(rt.terminal)
        main.drain()
        XCTAssertEqual(main.frames.map(\.kind).filter { $0 != .resize }, [.open])
    }

    func testLoginInTerminalWaitsForConnectingBuiltInClaudeWithoutQueuing() throws {
        let (model, rt, root) = try makeModel()
        defer { dispose(model, rt, root) }
        XCTAssertTrue(rt.terminal.startClaudeInNewSession())
        rt.terminal.markConnectingForTests()

        model.loginInTerminal(rt)
        XCTAssertEqual(model.tab, .terminal)
        XCTAssertTrue(rt.terminal.connecting)
        XCTAssertNil(rt.terminal.pendingLaunch)
        try assertLoginToast("连接后请在当前 Claude 会话中继续登录", model: model,
                             matrixRow: "点击「登录」，内置 Claude 正在连接")
        let main = FakePTY()
        main.attach(rt.terminal, launch: rt.terminal.launch)
        flushWrites(rt.terminal)
        main.drain()
        XCTAssertEqual(main.frames.map(\.kind), [.open])
        XCTAssertEqual(openFields(main.frames.first)?["cmd"] as? [String], TerminalSession.claudeCommand)
    }

    func testLoginInTerminalWithoutSessionQueuesFirstLoginBeforeBoot() throws {
        let (model, rt, root) = try makeModel()
        defer { dispose(model, rt, root) }
        // The socket fixture has no guest disk. Observe the queue before the tab switch
        // attempts to boot and clears it. testRunQueuesUntilOpenThenSendsOnce covers adoption.
        var queued: TerminalSession.Launch?
        let tabChange = model.$tab.sink { if $0 == .terminal { queued = rt.terminal.pendingLaunch } }
        defer { tabChange.cancel() }

        model.loginInTerminal(rt)
        XCTAssertEqual(queued, .claude, "the next connection starts Claude via OPEN.cmd, nothing typed")
        XCTAssertEqual(model.selectedID, rt.id)
        XCTAssertEqual(model.tab, .terminal)
        try assertLoginToast(nil, model: model, matrixRow: "点击「登录」，尚无会话（含上次会话已结束）")
        XCTAssertNotNil(rt.lastError, "the terminal tab attempted to boot")
    }

    func testLoginAfterManualReturnLeavesTheOldCommandToTheUser() throws {
        let (model, rt, root) = try makeModel()
        defer { dispose(model, rt, root) }
        let main = FakePTY()
        main.attach(rt.terminal)
        main.serve(.data(Data("Enter authorization code: ".utf8)))
        XCTAssertTrue(spin {
            rt.terminal.view.terminalStateSnapshot().visibleRows.contains { $0.text.contains("Enter authorization code:") }
        })
        rt.applyUIPreviewState(mode: .hostDirect, claude: nil)
        model.setTab(.browser)
        model.setTab(.terminal)
        XCTAssertEqual(model.tab, .terminal)
        try assertLoginToast(nil, model: model, matrixRow: "从侧栏选择终端，当前环境的主会话仍打开")
        try verifyLoginShot("terminal-login-return", model: model, runtime: rt)

        model.setTab(.overview)
        model.loginInTerminal(rt)
        flushWrites(rt.terminal)
        main.drain()
        XCTAssertEqual(main.frames.map(\.kind).filter { $0 != .resize }, [.open])
        XCTAssertEqual(model.toast?.message, "回到命令提示符后输入 claude")

        // The fake peer plays the old process and the shell. These DATA frames come from the user.
        rt.terminal.send(source: rt.terminal.view, data: [3])
        flushWrites(rt.terminal)
        main.drain()
        XCTAssertEqual(main.typed, ["\u{3}"])
        main.serve(.data(Data("\r\n^C\r\ncc01:~$ ".utf8)))
        XCTAssertTrue(spin {
            rt.terminal.view.terminalStateSnapshot().visibleRows.contains { $0.text.contains("cc01:~$") }
        })
        rt.terminal.send(source: rt.terminal.view, data: ArraySlice("claude\r".utf8))
        flushWrites(rt.terminal)
        main.drain()
        XCTAssertEqual(main.typed, ["\u{3}", "claude\r"])
    }
}

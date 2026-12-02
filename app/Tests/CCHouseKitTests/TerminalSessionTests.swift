import AppKit
import CCHCore
import Darwin
import Foundation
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

    private func adopt(cwd: String? = "/mnt/share/proj") {
        let fd = ours
        session.adopt(fd: fd, owner: nil, release: { [weak self] in
            self?.released += 1
            Darwin.close(fd)
            self?.ours = -1
        }, cwd: cwd)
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

    func testKeystrokesAndResizeReachThePeer() {
        start()
        adopt()
        _ = waitFrames(1)
        session.send(source: session.view, data: ArraySlice(Array("ls\r".utf8)))
        session.sizeChanged(source: session.view, newCols: 100, newRows: 30)
        session.changeDirectory("/mnt/share/it's")
        let frames = waitFrames(3)
        XCTAssertEqual(frames.map(\.kind), [.data, .resize, .data])
        XCTAssertEqual(frames.first?.payload, Data("ls\r".utf8))
        XCTAssertEqual(frames.last?.payload, Data("cd '/mnt/share/it'\\''s'\r".utf8))
    }

    /// 「在终端中登录」: `claude` typed before the session is up is sent right after the open frame,
    /// once; while live it goes straight out; closing drops anything still queued.
    func testRunQueuesUntilOpenThenSendsOnce() {
        start()
        session.run("claude")
        XCTAssertNotNil(session.pendingInput)
        adopt()
        let frames = waitFrames(2)
        XCTAssertEqual(frames.map(\.kind), [.open, .data])
        XCTAssertEqual(frames.last?.payload, Data("\u{15}claude\r".utf8))
        XCTAssertNil(session.pendingInput)
        session.run("claude -c")
        XCTAssertEqual(waitFrames(1).first?.payload, Data("\u{15}claude -c\r".utf8))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(drainPeer().isEmpty, "queued command must not be sent twice")
    }

    func testCloseDropsQueuedCommand() {
        start()
        session.run("claude")
        session.close()
        XCTAssertNil(session.pendingInput)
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
        session.changeDirectory("/tmp")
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

    private func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }

    func testBackgroundMatchesTabChrome() {
        start()
        let c = TerminalSession.background.usingColorSpace(.sRGB)!
        XCTAssertEqual(Int((c.redComponent * 255).rounded()), 0x13)
        XCTAssertEqual(Int((c.greenComponent * 255).rounded()), 0x16)
        XCTAssertEqual(Int((c.blueComponent * 255).rounded()), 0x1D)
        XCTAssertEqual(session.view.nativeBackgroundColor, TerminalSession.background)
    }
}

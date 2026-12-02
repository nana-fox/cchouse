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

    /// Issue #17: clicking 「在终端中登录」 while the main terminal is already live must never
    /// inject `claude` into the existing terminal's foreground program.
    func testLoginInTerminalDoesNotInjectIntoLiveSession() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch17-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let id = AccountID("cc01")!
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        try store.save(AccountConfig(id: id, displayName: "测试号", macAddress: "02:11:22:33:44:55",
                                     cpus: 2, memoryMiB: 2048, network: .hostDirect, proxy: nil,
                                     createdAt: Date(), machineIdB64: "AAAA"))
        let model = try AppModel(paths: paths)
        defer {
            model.shutdownControl()
            try? FileManager.default.removeItem(at: root)
        }
        let rt = try XCTUnwrap(model.runtime(id))

        var sv: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        var mainOurs = sv[0]
        let mainPeer = sv[1]
        _ = fcntl(mainPeer, F_SETFL, fcntl(mainPeer, F_GETFL) | O_NONBLOCK)
        var one: Int32 = 1
        _ = setsockopt(mainPeer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(mainOurs, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        defer {
            rt.terminal.close()
            if mainOurs >= 0 { Darwin.close(mainOurs) }
            Darwin.close(mainPeer)
        }

        let fd = mainOurs
        rt.terminal.adopt(fd: fd, owner: nil, release: {
            Darwin.close(fd)
            mainOurs = -1
        }, cwd: nil)
        XCTAssertTrue(rt.terminal.isLive)

        var decoder = PTYFrameDecoder()
        func drainMainPeer() -> [PTYFrame] {
            var out: [PTYFrame] = []
            var buf = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = read(mainPeer, &buf, buf.count)
                if n > 0 { out += (try? decoder.feed(Data(buf[0..<n]))) ?? []; continue }
                break
            }
            return out
        }

        var initial: [PTYFrame] = []
        XCTAssertTrue(spin { initial += drainMainPeer(); return initial.count >= 1 })
        XCTAssertEqual(initial.first?.kind, .open)

        // User switches back to overview and clicks 「在终端中登录」 while a foreground program is running.
        model.loginInTerminal(rt)

        var leaked: [PTYFrame] = []
        _ = spin(0.25) { leaked += drainMainPeer(); return !leaked.isEmpty }
        let leakedData = leaked.filter { $0.kind == .data }.compactMap { String(data: $0.payload, encoding: .utf8) }
        XCTAssertTrue(leakedData.isEmpty, "loginInTerminal injected input into live terminal: \(leakedData)")
    }

    // MARK: Issue #17 dedicated login session

    /// A fake guest PTY server on one end of a socketpair; the session adopts the other end.
    @MainActor private final class FakePTY {
        var ours: Int32
        let peer: Int32
        private var decoder = PTYFrameDecoder()
        private(set) var frames: [PTYFrame] = []
        private(set) var eof = false

        init() {
            var sv: [Int32] = [0, 0]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
            ours = sv[0]; peer = sv[1]
            _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) | O_NONBLOCK)
            var one: Int32 = 1
            _ = setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(ours, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        }

        func attach(_ session: TerminalSession, cwd: String? = nil) {
            let fd = ours
            session.adopt(fd: fd, owner: nil, release: { [weak self] in
                Darwin.close(fd)
                self?.ours = -1
            }, cwd: cwd)
        }

        @discardableResult
        func drain() -> [PTYFrame] {
            var buf = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = read(peer, &buf, buf.count)
                if n > 0 { frames += (try? decoder.feed(Data(buf[0..<n]))) ?? []; continue }
                if n == 0 { eof = true }
                break
            }
            return frames
        }

        var dataFrames: [PTYFrame] { frames.filter { $0.kind == .data } }

        deinit {
            if ours >= 0 { Darwin.close(ours) }
            Darwin.close(peer)
        }
    }

    private func makeModel() throws -> (AppModel, AccountRuntime, URL) {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch17-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let id = AccountID("cc01")!
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        try store.save(AccountConfig(id: id, displayName: "测试号", macAddress: "02:11:22:33:44:55",
                                     cpus: 2, memoryMiB: 2048, network: .hostDirect, proxy: nil,
                                     createdAt: Date(), machineIdB64: "AAAA"))
        let model = try AppModel(paths: paths)
        return (model, try XCTUnwrap(model.runtime(id)), root)
    }

    private func openCmd(_ f: PTYFrame?) -> [String]? {
        guard let f, f.kind == .open,
              let o = try? JSONSerialization.jsonObject(with: f.payload) as? [String: Any] else { return nil }
        return o["cmd"] as? [String]
    }

    /// (a) The login session asks guestd to exec `claude` directly; the main terminal stays a shell.
    func testLoginSessionOpensWithClaudeCommand() {
        let shell = TerminalSession(runtime: nil)
        let login = TerminalSession(runtime: nil, command: ["claude"])
        defer { shell.close(); login.close() }
        let a = FakePTY(), b = FakePTY()
        a.attach(shell)
        b.attach(login, cwd: "/mnt/share")
        XCTAssertTrue(spin { a.drain().count >= 1 && b.drain().count >= 1 })
        XCTAssertEqual(openCmd(a.frames.first), [])
        XCTAssertEqual(openCmd(b.frames.first), ["claude"])
        XCTAssertTrue(b.dataFrames.isEmpty, "nothing is typed into the login session")
    }

    /// A finished `claude` session reruns `claude` on Enter and says how to get back.
    func testLoginSessionEndOffersRerunAndReturn() {
        let login = TerminalSession(runtime: nil, command: ["claude"])
        defer { login.close() }
        let p = FakePTY()
        p.attach(login)
        XCTAssertTrue(spin { p.drain().count >= 1 })
        let exit = PTYFrame(.exit, Data("{\"code\":0}".utf8)).encoded()
        _ = exit.withUnsafeBytes { write(p.peer, $0.baseAddress!, exit.count) }
        XCTAssertTrue(spin { !login.isLive })
        let text = login.view.terminalStateSnapshot().visibleRows.map(\.text).joined(separator: "\n")
        XCTAssertTrue(text.contains("返回原终端"), text)
    }

    /// (b) Clicking 「在终端中登录」 again while the login session is live injects nothing anywhere
    /// and reuses the same session.
    func testLoginAgainWhileLoginSessionLiveInjectsNothing() throws {
        let (model, rt, root) = try makeModel()
        defer { rt.closeTerminals(); model.shutdownControl(); try? FileManager.default.removeItem(at: root) }
        let main = FakePTY(), login = FakePTY()
        main.attach(rt.terminal)
        let session = rt.startLoginTerminal(cwd: nil)
        XCTAssertEqual(session.command, ["claude"])
        login.attach(session)
        XCTAssertTrue(spin { main.drain().count >= 1 && login.drain().count >= 1 })

        XCTAssertTrue(rt.startLoginTerminal(cwd: nil) === session, "a live login session is reused, not reopened")
        model.loginInTerminal(rt)
        model.loginInTerminal(rt)
        _ = spin(0.25) { main.drain(); login.drain(); return false }
        XCTAssertTrue(main.dataFrames.isEmpty, "typed into the main terminal: \(main.dataFrames)")
        XCTAssertTrue(login.dataFrames.isEmpty, "typed into the login session: \(login.dataFrames)")
        XCTAssertEqual(login.frames.filter { $0.kind == .open }.count, 1, "no second open on the live login session")
        XCTAssertEqual(model.tab, .terminal)
    }

    /// (c) 「返回原终端」 closes only the login session. (d) Both count as active terminal work.
    func testDismissLoginKeepsMainTerminalAndActiveTerminalCountsBoth() throws {
        let (model, rt, root) = try makeModel()
        defer { rt.closeTerminals(); model.shutdownControl(); try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(rt.hasActiveTerminal)
        let main = FakePTY(), login = FakePTY()
        let session = rt.startLoginTerminal(cwd: nil)
        login.attach(session)
        XCTAssertTrue(rt.hasActiveTerminal, "a live login session alone is active terminal work")
        main.attach(rt.terminal)
        XCTAssertTrue(spin { main.drain().count >= 1 && login.drain().count >= 1 })

        rt.dismissLoginTerminal()
        XCTAssertNil(rt.loginTerminal)
        XCTAssertFalse(session.isLive)
        XCTAssertTrue(spin { login.drain(); return login.eof }, "login PTY closed")
        XCTAssertTrue(rt.terminal.isLive)
        _ = spin(0.2) { main.drain(); return main.eof }
        XCTAssertFalse(main.eof, "main terminal untouched")
        XCTAssertTrue(main.dataFrames.isEmpty)
        XCTAssertTrue(rt.hasActiveTerminal)

        // Stop / restart close both.
        rt.startLoginTerminal(cwd: nil)
        XCTAssertNotNil(rt.loginTerminal)
        rt.closeTerminals()
        XCTAssertNil(rt.loginTerminal)
        XCTAssertFalse(rt.terminal.isLive)
        XCTAssertFalse(rt.hasActiveTerminal)
    }

    /// (e) The login session wording avoids the retired jargon; the directory menu is not in the login bar.
    func testLoginSessionWordingAndNoDirectoryMenu() throws {
        let jargon = ["客机", "虚拟机", "宿主机", "底包", "OAuth", "VM"]
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/UI/Tabs.swift").standardizedFileURL, encoding: .utf8)
        let bar = try XCTUnwrap(src.components(separatedBy: "private var loginBar").last?
            .components(separatedBy: "private var mainBody").first)
        XCTAssertFalse(bar.contains("TerminalDirectoryMenu"), "no cd into claude from the login bar")
        XCTAssertTrue(bar.contains("dismissLoginTerminal()"))
        let session = TerminalSession(runtime: nil, command: ["claude"])
        let p = FakePTY()
        p.attach(session)
        session.close()
        let tail = session.view.terminalStateSnapshot().visibleRows.map(\.text).joined()
        for text in [TerminalTabView.loginSessionLabel, TerminalTabView.backToMainLabel, tail] {
            for bad in jargon { XCTAssertFalse(text.contains(bad), "\(bad) in \(text)") }
        }
        XCTAssertEqual(TerminalTabView.loginSessionLabel, "独立登录会话 · 原终端保持运行")
        XCTAssertEqual(TerminalTabView.backToMainLabel, "返回原终端")
    }
}

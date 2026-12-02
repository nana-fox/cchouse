import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

/// Issue #18: the first `claude` run downloads Claude Code for minutes and may time out or fail. The
/// terminal tab reads the PTY stream, says it is installing, tells the failures apart and offers 「重试安装」.
/// Both wrapper generations are covered: v0.1.1 images (generic failure after `timeout 300`) and the
/// newer ones (timeout / installer exit code / no executable / busy).
@MainActor
final class ClaudeInstallRecoveryTests: XCTestCase {
    private let jargon = ["客机", "虚拟机", "宿主机", "底包", "OAuth", "VM"]

    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(_ s: TimeInterval) { now = now.addingTimeInterval(s) }
    }

    private func monitor(_ clock: Clock) -> ClaudeInstallMonitor {
        ClaudeInstallMonitor(now: { clock.now })
    }

    private func feed(_ m: inout ClaudeInstallMonitor, _ text: String) {
        m.feed(Data(text.utf8))
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/\(path)").standardizedFileURL, encoding: .utf8)
    }

    // MARK: installing

    func testOldWrapperStartLineAndInstallerProgressShowInstalling() {
        let clock = Clock()
        var m = monitor(clock)
        XCTAssertEqual(m.phase, .idle)
        feed(&m, "alex@cc01:~$ claude\r\n正在从官方渠道安装 Claude Code…\r\n")
        XCTAssertEqual(m.phase, .installing(detail: nil))
        feed(&m, "\u{1b}[1;34mInstalling Claude Code native build 2.1.333...\u{1b}[0m\r\n")
        XCTAssertEqual(m.phase, .installing(detail: "Installing Claude Code native build 2.1.333…"))
    }

    func testInstallerProgressAloneStartsInstalling() {
        var m = monitor(Clock())
        feed(&m, "Installing Claude Code native build 2.1.333...\n")
        XCTAssertEqual(m.phase, .installing(detail: "Installing Claude Code native build 2.1.333…"))
    }

    /// Bytes split mid-escape and mid-UTF-8 character, as PTY reads do.
    func testChunkedStreamWithEscapesAndSplitCharacters() {
        var m = monitor(Clock())
        let bytes = Array("\u{1b}[2K\r\u{1b}]0;title\u{07}正在从官方渠道安装 Claude Code…\r\n\u{1b}[32mInstalling Claude Code native build 2.1.333...\u{1b}[0m\r\n".utf8)
        for b in bytes { m.feed(Data([b])) } // one byte at a time
        XCTAssertEqual(m.phase, .installing(detail: "Installing Claude Code native build 2.1.333…"))
    }

    // MARK: failures

    func testNewWrapperTimeout() {
        var m = monitor(Clock())
        feed(&m, "正在从官方渠道安装 Claude Code…\n")
        feed(&m, "\u{1b}[31mClaude Code 安装超时（超过 5 分钟）。请检查账号网络后重试。\u{1b}[0m\n")
        XCTAssertEqual(m.phase, .failed(.timeout))
    }

    func testOldWrapperGenericFailureAfterLongInstallIsTimeout() {
        let clock = Clock()
        var m = monitor(clock)
        feed(&m, "正在从官方渠道安装 Claude Code…\n")
        clock.advance(285)
        feed(&m, "Claude Code 安装失败。请检查账号环境的网络后重试。\n")
        XCTAssertEqual(m.phase, .failed(.timeout))
    }

    func testOldWrapperGenericFailureSoonAfterStartIsGeneric() {
        let clock = Clock()
        var m = monitor(clock)
        feed(&m, "正在从官方渠道安装 Claude Code…\n")
        clock.advance(40)
        feed(&m, "Claude Code 安装失败。请检查账号环境的网络后重试。\n")
        XCTAssertEqual(m.phase, .failed(.generic))
    }

    func testInstallerErrorWithExitCode() {
        var m = monitor(Clock())
        feed(&m, "正在从官方渠道安装 Claude Code…\n")
        feed(&m, "Claude Code 官方安装器返回错误（退出码 22）。请稍后重试。\n")
        XCTAssertEqual(m.phase, .failed(.installerError(exitCode: 22)))
        // A trailing generic line from the same run does not hide the specific reason.
        feed(&m, "Claude Code 安装失败。请检查账号环境的网络后重试。\n")
        XCTAssertEqual(m.phase, .failed(.installerError(exitCode: 22)))
    }

    func testMissingExecutable() {
        var m = monitor(Clock())
        feed(&m, "正在从官方渠道安装 Claude Code…\n安装器已结束，但未生成可执行文件 ~/.local/bin/claude。\n")
        XCTAssertEqual(m.phase, .failed(.missingBinary))
    }

    /// Verbatim lines of the newer `guest-image/files/claude` wrapper.
    func testNewWrapperLinesVerbatim() {
        let start = "正在从官方渠道安装 Claude Code（2.1.333），首次下载可能需要几分钟，请稍候…\n"
        let cases: [(String, ClaudeInstallFailure)] = [
            ("Claude Code 安装超时。请重新运行 claude 重试。\n", .timeout),
            ("Claude Code 官方安装器返回错误（退出码 3）。请重新运行 claude 重试。\n", .installerError(exitCode: 3)),
            ("Claude Code 官方安装器未生成可执行文件。请重新运行 claude 重试。\n", .missingBinary),
        ]
        for (line, failure) in cases {
            var m = monitor(Clock())
            feed(&m, start)
            XCTAssertEqual(m.phase, .installing(detail: nil))
            feed(&m, line)
            XCTAssertEqual(m.phase, .failed(failure), line)
        }
    }

    func testOfflineIsDistinct() {
        var m = monitor(Clock())
        feed(&m, "无法连接 Claude Code 官方安装服务。请先为账号环境联网，再运行 claude。\r\n")
        XCTAssertEqual(m.phase, .failed(.offline))
    }

    func testInstallInAnotherTerminalIsBusy() {
        var m = monitor(Clock())
        feed(&m, "Claude Code 正在另一个终端安装，请稍后重试。\n")
        XCTAssertEqual(m.phase, .failed(.busy))
    }

    // MARK: back to idle

    func testInstallCompleteWelcomeAndLoginPromptsReturnToIdle() {
        for done in ["✅ Installation complete!\n", "\u{1b}[1mWelcome to Claude Code\u{1b}[0m",
                     "Choose the text style that looks best with your terminal",
                     "Select login method:\n", "Claude account with subscription"] {
            var m = monitor(Clock())
            feed(&m, "正在从官方渠道安装 Claude Code…\n")
            feed(&m, done) // TUI screens often arrive without a trailing newline
            XCTAssertEqual(m.phase, .idle, done)
        }
        var failed = monitor(Clock())
        feed(&failed, "Claude Code 正在另一个终端安装，请稍后重试。\n")
        feed(&failed, "Welcome to Claude Code\n")
        XCTAssertEqual(failed.phase, .idle, "a later successful run clears an earlier failure")
    }

    func testLoggedInClearsState() {
        var m = monitor(Clock())
        feed(&m, "正在从官方渠道安装 Claude Code…\n")
        m.noteLoggedIn(nil)
        m.noteLoggedIn(false)
        XCTAssertEqual(m.phase, .installing(detail: nil), "unknown / logged out changes nothing")
        m.noteLoggedIn(true)
        XCTAssertEqual(m.phase, .idle)
    }

    func testRetryStartsAFreshRun() {
        let clock = Clock()
        var m = monitor(clock)
        feed(&m, "正在从官方渠道安装 Claude Code…\n")
        clock.advance(290)
        feed(&m, "Claude Code 安装失败。\n")
        XCTAssertEqual(m.phase, .failed(.timeout))
        m.reset()
        XCTAssertEqual(m.phase, .idle)
        feed(&m, "Claude Code 安装失败。\n")
        XCTAssertEqual(m.phase, .failed(.generic), "the old start time does not leak into a new run")
    }

    func testLongOutputWithoutNewlinesStaysBounded() {
        var m = monitor(Clock())
        m.feed(Data(repeating: 0x61, count: 512 * 1024))
        XCTAssertLessThanOrEqual(m.bufferedBytes, ClaudeInstallMonitor.maxLine)
        XCTAssertEqual(m.phase, .idle)
    }

    // MARK: wording

    func testFailureMessagesAreDistinctAndPlain() {
        let failures: [ClaudeInstallFailure] = [.timeout, .offline, .installerError(exitCode: 22),
                                                .installerError(exitCode: nil), .missingBinary, .busy, .generic]
        let messages = failures.map(\.message)
        XCTAssertEqual(Set(messages).count, messages.count)
        XCTAssertTrue(ClaudeInstallFailure.timeout.message.contains("超时"))
        XCTAssertTrue(ClaudeInstallFailure.offline.message.contains("无法连接"))
        XCTAssertTrue(ClaudeInstallFailure.installerError(exitCode: 22).message.contains("退出码 22"))
        XCTAssertTrue(ClaudeInstallFailure.busy.message.contains("另一个终端"))
        let all = messages + [ClaudeInstallBanner.installingTitle, ClaudeInstallBanner.retryTitle,
                              ClaudeInstallBanner.installingHint, ClaudeLoginGuide.firstRun]
        for text in all { for word in jargon { XCTAssertFalse(text.contains(word), "\(word) in \(text)") } }
    }

    func testFirstRunHintMentionsInstall() {
        let hint = ClaudeLoginGuide.firstRun
        for word in ["首次运行 Claude Code", "自动", "安装", "回车", "默认主题", "Claude 订阅账号", "内置浏览器", "自动打开"] {
            XCTAssertTrue(hint.contains(word), word)
        }
    }

    func testTerminalBannerWiring() throws {
        let tabs = try source("UI/Tabs.swift")
        let terminal = try XCTUnwrap(tabs.components(separatedBy: "struct TerminalTabView: View").last?
            .components(separatedBy: "private struct TerminalDirectoryMenu").first)
        XCTAssertTrue(terminal.contains("case .installing(let detail)"))
        XCTAssertTrue(terminal.contains("case .failed(let failure)"))
        XCTAssertTrue(terminal.contains("ProgressView()"))
        XCTAssertTrue(terminal.contains("ClaudeInstallBanner.retryTitle"))
        XCTAssertTrue(terminal.contains("model.loginInTerminal(rt)"), "重试安装 types claude again")
        XCTAssertTrue(terminal.contains("ClaudeLoginGuide.showsInTerminal(loggedIn: rt.claude?.loggedIn)"))
        XCTAssertEqual(ClaudeInstallBanner.retryTitle, "重试安装")
        XCTAssertEqual(ClaudeInstallBanner.installingTitle, "正在安装 Claude Code…")
    }

    // MARK: TerminalSession end to end (real socketpair, real PTY frames)

    private func spin(_ timeout: TimeInterval = 3, until cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return cond()
    }

    private func drain(_ fd: Int32, _ decoder: inout PTYFrameDecoder) -> [PTYFrame] {
        var out: [PTYFrame] = []
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(fd, &buf, buf.count)
            guard n > 0 else { break }
            out += (try? decoder.feed(Data(buf[0..<n]))) ?? []
        }
        return out
    }

    func testTerminalSessionPublishesPhaseAndRetrySendsClaude() throws {
        var sv: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        let ours = sv[0], peer = sv[1]
        _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) | O_NONBLOCK)
        var one: Int32 = 1
        _ = setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(ours, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        defer { Darwin.close(peer) }
        let session = TerminalSession(runtime: nil)
        session.adopt(fd: ours, owner: nil, release: { Darwin.close(ours) }, cwd: nil)
        defer { session.close() }
        var decoder = PTYFrameDecoder()
        var frames: [PTYFrame] = []
        XCTAssertTrue(spin { frames += drain(peer, &decoder); return !frames.isEmpty }) // .open

        func serve(_ bytes: [UInt8]) {
            let d = PTYFrame.data(Data(bytes)).encoded()
            _ = d.withUnsafeBytes { write(peer, $0.baseAddress!, d.count) }
        }
        // The installing line split across two frames, in the middle of a UTF-8 character.
        let start = Array("\u{1b}[33m正在从官方渠道安装 Claude Code…\u{1b}[0m\r\n".utf8)
        serve(Array(start[0..<9]))
        serve(Array(start[9...]))
        XCTAssertTrue(spin { session.claudeInstall == .installing(detail: nil) }, "\(session.claudeInstall)")
        serve(Array("Installing Claude Code native build 2.1.333...\r\n".utf8))
        XCTAssertTrue(spin { session.claudeInstall == .installing(detail: "Installing Claude Code native build 2.1.333…") })
        serve(Array("Claude Code 官方安装器返回错误（退出码 7）。\r\n".utf8))
        XCTAssertTrue(spin { session.claudeInstall == .failed(.installerError(exitCode: 7)) }, "\(session.claudeInstall)")

        session.retryClaudeInstall()
        XCTAssertEqual(session.claudeInstall, .idle, "retry clears the failure at once")
        frames = []
        XCTAssertTrue(spin { frames += drain(peer, &decoder); return !frames.isEmpty })
        XCTAssertEqual(frames.first?.payload, Data("\u{15}claude\r".utf8))

        serve(Array("Claude Code 正在另一个终端安装，请稍后重试。\r\n".utf8))
        XCTAssertTrue(spin { session.claudeInstall == .failed(.busy) })
        session.noteClaudeLoggedIn(true)
        XCTAssertEqual(session.claudeInstall, .idle)

        serve(Array("无法连接 Claude Code 官方安装服务。\r\n".utf8))
        XCTAssertTrue(spin { session.claudeInstall == .failed(.offline) })
        session.close()
        XCTAssertEqual(session.claudeInstall, .idle, "close resets")
    }

    /// 「打开终端，运行 Claude」 / 「在终端中登录」 / 「重试安装」 all go through the same reset + `claude`;
    /// before the PTY is up the command is queued (no account is booted in this test).
    func testLoginInTerminalClearsFailureAndQueuesClaude() throws {
        let session = TerminalSession(runtime: nil)
        session.ingest(Data("Claude Code 正在另一个终端安装，请稍后重试。\n".utf8))
        XCTAssertEqual(session.claudeInstall, .failed(.busy))
        session.retryClaudeInstall()
        XCTAssertEqual(session.claudeInstall, .idle)
        XCTAssertEqual(session.pendingInput, Data("\u{15}claude\r".utf8))

        let app = try source("AppModel.swift")
        let login = try XCTUnwrap(app.components(separatedBy: "func loginInTerminal(_ rt: AccountRuntime) {").last?
            .components(separatedBy: "\n    }").first)
        XCTAssertTrue(login.contains("rt.terminal.retryClaudeInstall()"))
        XCTAssertFalse(login.contains("rt.terminal.run(\"claude\")"))
    }
}

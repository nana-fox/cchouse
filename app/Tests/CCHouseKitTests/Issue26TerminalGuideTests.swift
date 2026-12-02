import CCHCore
import XCTest
@testable import CCHouseKit

/// Issue #26: the hint above the built-in terminal follows the account's real next step
/// (download Claude Code → connect the network → log in) instead of always showing the login steps.
@MainActor
final class Issue26TerminalGuideTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/\(path)").standardizedFileURL, encoding: .utf8)
    }

    private let jargon = ["客机", "虚拟机", "宿主机", "底包", "OAuth", "VM"]
    /// The login steps only make sense once Claude Code is there and the account can reach the network.
    private let loginSteps = ["默认主题", "Claude 订阅账号", "浏览器"]
    private let online: [NetworkMode] = NetworkMode.allCases.filter { $0 != .offline }

    private func assertNoLoginSteps(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        for word in loginSteps { XCTAssertFalse(text.contains(word), "不应出现「\(word)」：\(text)", file: file, line: line) }
        for word in jargon { XCTAssertFalse(text.contains(word), word, file: file, line: line) }
    }

    // MARK: state selection

    func testMissingClaudeCodeAndOfflineAsksToDownloadAndMentionsTheNetwork() {
        XCTAssertEqual(TerminalGuide.current(claudeInstalled: false, mode: .offline, loggedIn: false), .downloadClaudeCode(offline: true))
        let text = TerminalGuide.downloadClaudeCode(offline: true).message
        XCTAssertTrue(text.contains("下载 Claude Code"), text)
        XCTAssertTrue(text.contains("偏好设置 → Claude Code"), text)
        XCTAssertFalse(text.contains("偏好设置 → 运行环境"), text)
        XCTAssertTrue(text.contains("未联网"), text)
        XCTAssertTrue(text.contains("联网后"), text)
        XCTAssertTrue(text.contains("登录授权"), text)
        assertNoLoginSteps(text)
    }

    func testMissingClaudeCodeAndOnlineAsksToDownloadOnly() {
        for mode in online {
            XCTAssertEqual(TerminalGuide.current(claudeInstalled: false, mode: mode, loggedIn: false),
                           .downloadClaudeCode(offline: false), "\(mode)")
        }
        let text = TerminalGuide.downloadClaudeCode(offline: false).message
        XCTAssertTrue(text.contains("下载 Claude Code"), text)
        XCTAssertTrue(text.contains("偏好设置 → Claude Code"), text)
        XCTAssertFalse(text.contains("偏好设置 → 运行环境"), text)
        XCTAssertFalse(text.contains("未联网"), text)
        assertNoLoginSteps(text)
    }

    func testClaudeCodeReadyButOfflineAsksToConnect() {
        XCTAssertEqual(TerminalGuide.current(claudeInstalled: true, mode: .offline, loggedIn: false), .connectNetwork)
        let text = TerminalGuide.connectNetwork.message
        XCTAssertTrue(text.contains("未联网"), text)
        XCTAssertTrue(text.contains("配置网络"), text)
        XCTAssertTrue(text.contains("登录授权 Claude Code"), text)
        assertNoLoginSteps(text)
        XCTAssertEqual(TerminalGuide.connectNetwork.actionTitle, "配置网络")
    }

    func testClaudeCodeReadyAndOnlineShowsTheLoginSteps() {
        for mode in online {
            XCTAssertEqual(TerminalGuide.current(claudeInstalled: true, mode: mode, loggedIn: false), .login, "\(mode)")
        }
        XCTAssertEqual(TerminalGuide.login.message, ClaudeLoginGuide.firstRun)
        XCTAssertNil(TerminalGuide.login.actionTitle, "login steps need no button")
    }

    /// Logged in, or status not read yet: no hint, whatever the cache or the network (same rule as ClaudeLoginGuide).
    func testLoggedInOrUnknownShowsNothing() {
        for installed in [true, false] {
            for mode in NetworkMode.allCases {
                for loggedIn in [true, nil] as [Bool?] {
                    XCTAssertNil(TerminalGuide.current(claudeInstalled: installed, mode: mode, loggedIn: loggedIn),
                                 "installed=\(installed) \(mode) loggedIn=\(String(describing: loggedIn))")
                    XCTAssertFalse(ClaudeLoginGuide.showsInTerminal(loggedIn: loggedIn))
                }
            }
        }
    }

    // MARK: download button

    func testDownloadActionFollowsTheCacheState() {
        XCTAssertEqual(TerminalGuide.downloadAction(.idle), .download)
        XCTAssertEqual(TerminalGuide.downloadAction(.working(title: "正在下载 Claude Code", detail: "12 MB / 60 MB", fraction: 0.2)),
                       .cancel(progress: 0.2))
        XCTAssertEqual(TerminalGuide.downloadAction(.working(title: "正在校验", detail: nil, fraction: nil)), .cancel(progress: nil))
        XCTAssertEqual(TerminalGuide.downloadAction(.failed("网络中断", detail: nil)), .retry)
        XCTAssertEqual(TerminalGuide.DownloadAction.download.title, "下载 Claude Code")
        XCTAssertEqual(TerminalGuide.DownloadAction.cancel(progress: nil).title, "取消")
        XCTAssertEqual(TerminalGuide.DownloadAction.retry.title, "重试")
    }

    func testDownloadStatusLineShowsProgressAndFailure() {
        XCTAssertNil(TerminalGuide.downloadStatus(.idle))
        XCTAssertEqual(TerminalGuide.downloadStatus(.working(title: "正在下载 Claude Code", detail: "12 MB / 60 MB", fraction: 0.2)),
                       "正在下载 Claude Code · 12 MB / 60 MB")
        XCTAssertEqual(TerminalGuide.downloadStatus(.working(title: "正在校验", detail: nil, fraction: nil)), "正在校验")
        XCTAssertEqual(TerminalGuide.downloadStatus(.failed("网络中断", detail: nil)), "Claude Code 下载失败：网络中断")
    }

    // MARK: wiring (TerminalTabView)

    func testTerminalTabUsesTheGuideAndItsActions() throws {
        let tabs = try source("UI/Tabs.swift")
        let terminal = try XCTUnwrap(tabs.components(separatedBy: "struct TerminalTabView: View").last?
            .components(separatedBy: "private struct TerminalDirectoryMenu").first)
        XCTAssertTrue(terminal.contains("TerminalGuide.current(claudeInstalled: model.claudeCache.isInstalled, mode: rt.mode, loggedIn: rt.claude?.loggedIn)"))
        XCTAssertTrue(terminal.contains("ClaudeLoginGuide.firstRun"), "V014: login steps still come from ClaudeLoginGuide")
        XCTAssertTrue(terminal.contains("model.downloadClaudeCode()"))
        XCTAssertTrue(terminal.contains("model.cancelClaudeCode()"))
        XCTAssertTrue(terminal.contains("model.sheet = .replaceNode(rt)"))
        XCTAssertFalse(terminal.contains("if ClaudeLoginGuide.showsInTerminal(loggedIn: rt.claude?.loggedIn) {"),
                       "the hint no longer depends on the login status alone")
    }

    // MARK: live model

    func testOfflineAccountWithoutClaudeCodeOnTheRealModel() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch26-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let id = AccountID("cc01")!
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        try store.save(AccountConfig(id: id, displayName: "工作号", macAddress: "02:11:22:33:44:55",
                                     cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                                     createdAt: Date(), machineIdB64: "AAAA"))
        let model = try AppModel(paths: paths)
        defer { model.shutdownControl(); try? FileManager.default.removeItem(at: root) }
        let rt = try XCTUnwrap(model.runtime(id))
        XCTAssertFalse(model.claudeCache.isInstalled, "fresh data dir has no Claude Code")
        let guide = TerminalGuide.current(claudeInstalled: model.claudeCache.isInstalled, mode: rt.mode, loggedIn: false)
        XCTAssertEqual(guide, .downloadClaudeCode(offline: true))
        assertNoLoginSteps(guide?.message ?? "")
    }
}

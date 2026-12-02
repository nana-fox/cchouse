import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

/// v0.1.4 UI / flow fixes: #8 (disabled download reason while 高级选项 is folded), #9 (GitHub rate limit),
/// #10 (sidebar accounts as real buttons), #11 (first-run Claude Code hint), #12 (cancelling the login banner).
@MainActor
final class V014UITests: XCTestCase {
    private func source(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/\(path)").standardizedFileURL, encoding: .utf8)
    }

    /// User-facing wording the app no longer uses (docs/contracts/v0.1.2-plan.md · 统一用词).
    private let jargon = ["客机", "虚拟机", "宿主机", "底包", "OAuth", "VM"]

    // MARK: fixtures

    /// Short root under /tmp: control.sock must fit a unix socket path.
    private func makeModel() throws -> (AppModel, AccountRuntime, URL) {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch14-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let id = AccountID("cc01")!
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        try store.save(AccountConfig(id: id, displayName: "工作号", macAddress: "02:11:22:33:44:55",
                                     cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                                     createdAt: Date(), machineIdB64: "AAAA"))
        let model = try AppModel(paths: paths)
        let rt = try XCTUnwrap(model.runtime(id))
        return (model, rt, root)
    }

    private func dispose(_ model: AppModel, _ root: URL) {
        model.shutdownControl()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: #8 download disabled while 高级选项 is folded

    func testDisabledReasonShowsNextToTheButtonWhenAdvancedIsFolded() {
        let bad = "仅支持 https:// 下载链接"
        // Folded: the reason has to be on the first screen, next to the disabled button.
        XCTAssertEqual(BaseSetupView.foldedProblem(bad, advancedVisible: false), bad)
        // Unfolded: it already sits under the link field; not twice.
        XCTAssertNil(BaseSetupView.foldedProblem(bad, advancedVisible: true))
        XCTAssertNil(BaseSetupView.foldedProblem(nil, advancedVisible: false))
    }

    func testRestoreOfficialOfferedForAnyOtherLink() {
        let official = "https://github.com/nana-fox/cchouse/releases/download/v0.1.4/cchouse-base-arm64.tar.zst"
        XCTAssertTrue(BaseSetupView.offersRestore(url: "http://mirror.example/base.tar.zst", official: official))
        XCTAssertTrue(BaseSetupView.offersRestore(url: "", official: official))
        XCTAssertFalse(BaseSetupView.offersRestore(url: " \(official) ", official: official))
        XCTAssertFalse(BaseSetupView.offersRestore(url: "http://mirror.example/base.tar.zst", official: ""), "no official link to restore")
    }

    /// The real setup: an http mirror disables the button; the folded form gets the reason and the restore button.
    func testInvalidMirrorKeepsReasonAndRestoreOnFirstScreen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-v014-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = BaseSetup(store: AccountStore(paths: CCHPaths(root: root))) { _ in }
        setup.url = "http://mirror.example/cchouse-base.tar.zst"
        XCTAssertNotNil(setup.downloadProblem)
        XCTAssertFalse(setup.needsSource, "高级选项 stays folded for a typed link")
        XCTAssertEqual(BaseSetupView.foldedProblem(setup.downloadProblem, advancedVisible: false), setup.downloadProblem)

        let src = try source("UI/BaseSetupView.swift")
        let form = try XCTUnwrap(src.components(separatedBy: "@ViewBuilder private var form").last?
            .components(separatedBy: "DisclosureGroup(").first)
        XCTAssertTrue(form.contains("Self.foldedProblem("), "reason rendered next to the primary button")
        XCTAssertTrue(form.contains("restoreButton"), "「恢复官方地址」 next to the primary button")
        XCTAssertTrue(src.contains("Button(\"恢复官方地址\")"))
    }

    // MARK: #9 GitHub rate limit

    func testRateLimitedUpdateRowIsPlainAndOpensReleasePage() throws {
        let page = URL(string: "https://github.com/nana-fox/cchouse/releases")!
        XCTAssertEqual(PreferencesSheet.updateSubtitle(.rateLimited(page), current: "0.1.4"),
                       "GitHub 匿名检查次数已用完，请稍后再试")
        XCTAssertEqual(PreferencesSheet.updateSubtitle(.idle, current: "0.1.4"), "当前 0.1.4 · 只在点击时访问 GitHub")
        let src = try source("UI/NodeSheet.swift")
        let row = try XCTUnwrap(src.components(separatedBy: "private var updateRow").last?
            .components(separatedBy: "@State private var showUninstall").first)
        XCTAssertTrue(row.contains("case .rateLimited(let page)"))
        XCTAssertTrue(row.contains("Button(\"打开 GitHub 发布页\") { model.maintenance.openReleasePage(page) }"))
    }

    // MARK: #10 sidebar accounts in the accessibility tree

    func testSidebarRowAccessibilityLabelAndTraits() {
        XCTAssertEqual(SidebarRow.accessibilityLabel(name: "工作号", status: "东京 · 已关机"), "工作号，东京 · 已关机")
        XCTAssertEqual(SidebarRow.accessibilityTraits(active: true), [.isButton, .isSelected])
        XCTAssertEqual(SidebarRow.accessibilityTraits(active: false), [.isButton])
        XCTAssertEqual(SidebarRow.accessibilityIdentifier(AccountID("cc01")!), "sidebar.account.cc01")
    }

    func testSidebarRowIsANativeButton() throws {
        let src = try source("UI/RootView.swift")
        let row = try XCTUnwrap(src.components(separatedBy: "struct SidebarRow: View").last?
            .components(separatedBy: "struct WorkspaceView").first)
        XCTAssertTrue(row.contains("Button { model.selectedID = rt.id }"), "a real button, not a tap gesture")
        XCTAssertFalse(row.contains(".onTapGesture"))
        XCTAssertTrue(row.contains(".accessibilityLabel(Self.accessibilityLabel("))
        XCTAssertTrue(row.contains(".accessibilityAddTraits(Self.accessibilityTraits(active: active))"))
        XCTAssertTrue(row.contains(".accessibilityIdentifier(Self.accessibilityIdentifier(rt.id))"))
    }


    // MARK: #11 first-run Claude Code hint

    func testFirstRunHintSaysWhatToPress() {
        let hint = ClaudeLoginGuide.firstRun
        for word in ["首次运行 Claude Code", "回车", "默认主题", "Claude 订阅账号", "内置浏览器", "自动打开"] {
            XCTAssertTrue(hint.contains(word), word)
        }
        for word in jargon { XCTAssertFalse(hint.contains(word), word) }
    }

    func testFirstRunHintOnTheReadyPageAndTheTerminal() throws {
        let sheet = try source("UI/NodeSheet.swift")
        let ready = try XCTUnwrap(sheet.components(separatedBy: "case .ready(let id):").dropFirst().first?
            .components(separatedBy: "private var nodeFields").first)
        XCTAssertTrue(ready.contains("ClaudeLoginGuide.firstRun"), "新建账号完成页")
        let tabs = try source("UI/Tabs.swift")
        let terminal = try XCTUnwrap(tabs.components(separatedBy: "struct TerminalTabView: View").last?
            .components(separatedBy: "private struct TerminalDirectoryMenu").first)
        XCTAssertTrue(terminal.contains("ClaudeLoginGuide.firstRun"), "终端首次引导")
        XCTAssertTrue(ClaudeLoginGuide.showsInTerminal(loggedIn: false))
        XCTAssertFalse(ClaudeLoginGuide.showsInTerminal(loggedIn: true))
        XCTAssertFalse(ClaudeLoginGuide.showsInTerminal(loggedIn: nil), "status not read yet: no hint")
    }

    // MARK: #12 cancelling the login banner

    func testCancelLoginGoesBackToTheTerminalWithAToast() throws {
        let (model, rt, root) = try makeModel()
        defer { dispose(model, root) }
        model.selectedID = rt.id
        model.tab = .browser
        model.oauthPending = rt.id
        model.cancelOAuth()
        XCTAssertNil(model.oauthPending)
        XCTAssertEqual(model.tab, .terminal)
        XCTAssertEqual(model.toast?.message, "已取消本次登录授权，可在终端重新运行 claude 发起登录")
        XCTAssertEqual(rt.vmState, .stopped, "cancelling never boots the account")
    }

    func testCancelLoginForAnotherAccountKeepsTheCurrentTab() throws {
        let (model, rt, root) = try makeModel()
        defer { dispose(model, root) }
        model.selectedID = nil
        model.tab = .browser
        model.oauthPending = rt.id
        model.cancelOAuth()
        XCTAssertNil(model.oauthPending)
        XCTAssertEqual(model.tab, .browser, "only the account on screen switches")
        XCTAssertEqual(model.toast?.message, "已取消本次登录授权，可在终端重新运行 claude 发起登录")
    }
}

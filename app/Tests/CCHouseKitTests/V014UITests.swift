import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

/// v0.1.4 UI / flow fixes: #8 (disabled download reason while 高级选项 is folded), #9 (GitHub rate limit),
/// #10 (sidebar accounts as real buttons), #11 (first-run Claude Code hint, now frozen off), #12 (cancelling the login banner).
@MainActor
final class V014UITests: XCTestCase {
    // Source lint for wiring and terminology.
    private func source(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/\(path)").standardizedFileURL, encoding: .utf8)
    }

    /// User-facing wording the app no longer uses (docs/contracts/v0.1.2-plan.md · 统一用词).
    private let jargon = ["客机", "虚拟机", "宿主机", "底包", "OAuth", "VM"]

    func testDesktopUpdateNamesAccountAndBothVersions() {
        XCTAssertEqual(DesktopOpenPrompt.updateMessage(account: "工作", current: "1.0", target: "1.1"),
                       "仅更新环境「工作」中的应用。\n1.0 → 1.1")
    }

    func testBackupAndAccountRiskCopy() {
        for message in [DialogsModifier.resetMessage, DialogsModifier.deleteMessage] {
            XCTAssertTrue(message.contains("备份不含桌面应用资料"))
            XCTAssertTrue(message.contains("其他文件"))
        }
        let standard = ExportSheetSpec.summaryNote(mode: .offline, needsBinding: false)
        let withNode = ExportSheetSpec.summaryNote(mode: .fixedNode, needsBinding: false)
        XCTAssertEqual(standard, "备份保留环境配置、已有的 Claude Code 和浏览器资料，不包含桌面应用的资料和登录状态、服务扩展数据或其他工作文件，恢复后可能需要重新登录。")
        XCTAssertEqual(withNode, "备份保留环境配置（含加密的网络凭据）、已有的 Claude Code 和浏览器资料，不包含桌面应用的资料和登录状态、服务扩展数据或其他工作文件，恢复后可能需要重新登录。")
        XCTAssertEqual(ExportSheetSpec.derive(phase: .form, mode: .offline, needsBinding: false, lifecycleRefusal: nil, stopping: false).nodeNote, nil)
        XCTAssertEqual(ExportSheetSpec.derive(phase: .form, mode: .fixedNode, needsBinding: false, lifecycleRefusal: nil, stopping: false).nodeNote, withNode)
        XCTAssertEqual(ExportBackupSheet.exportNote, standard)
        XCTAssertTrue(DialogsModifier.resetMessage.contains("保留网络配置和项目文件夹授权"))
        XCTAssertTrue(DialogsModifier.deleteMessage.contains("永久删除"))
        XCTAssertTrue(DialogsModifier.deleteMessage.contains("Mac 上已授权的项目文件夹"))
    }

    func testBackupPreviewDoesNotClaimSignIn() throws {
        let sheet = try source("UI/BackupSheets.swift")
        for label in ["Claude 登录", "浏览器登录"] {
            XCTAssertFalse(sheet.contains(label), label)
        }
    }

    func testActionableTerminology() {
        let pauseStopped = AccountBackupCoordinator.BackupError.exportCleanupFailed(step: .pauseBrowser, stopped: true)
        XCTAssertEqual(ExportBackupSheet.exportError(pauseStopped), "导出已中止，环境已关机。未能确认浏览器已暂停，请重试导出。")
        let pauseNotStopped = AccountBackupCoordinator.BackupError.exportCleanupFailed(step: .pauseBrowser, stopped: false)
        XCTAssertEqual(ExportBackupSheet.exportError(pauseNotStopped), "无法确认已完成暂停内置浏览器，导出已中止。未能确认环境已关机，环境操作仍被锁定。")
        let resumeStopped = AccountBackupCoordinator.BackupError.exportCleanupFailed(step: .resumeBrowser, stopped: true)
        XCTAssertEqual(ExportBackupSheet.exportError(resumeStopped), "无法确认已完成恢复内置浏览器，导出已中止。环境已关机。")
        XCTAssertEqual(ExportBackupSheet.exportError(AccountBackupCoordinator.BackupError.exportStopUnconfirmed),
                       "未能确认临时环境已关机，导出已中止，环境操作仍被锁定。")
        XCTAssertEqual(ExportBackupSheet.exportError(AccountBackupCoordinator.BackupError.guestFailed("未能确认浏览器已暂停。")),
                       "未能确认浏览器已暂停。")
        // Stale token wording is no longer special-cased; real pause failures come through exportCleanupFailed(.pauseBrowser, ...) or chromiumPause.
        let staleLiteral = AccountBackupCoordinator.BackupError.guestFailed("账号环境未返回有效的浏览器暂停令牌")
        XCTAssertEqual(ExportBackupSheet.exportError(staleLiteral), "账号环境未返回有效的浏览器暂停令牌")
        XCTAssertEqual(DisconnectBanner.restartMessage, "网络异常，已暂停联网，请先保存工作。")
        XCTAssertEqual(NodeSpec.disabledProtocols[.hysteria2], "当前不支持 Hysteria2，请换用支持的网络链接。")
        XCTAssertEqual(DesktopAppRowSpec.derive(.init(memoryRequired: true)).text, "环境内存不足")
        XCTAssertEqual(DesktopAppRowSpec.derive(.init(stopped: true)).text, "环境已关机")
        let direct = PluginRowSpec.Facts(phase: .notAllowed, enabled: false, toggleAllowed: false, hostDirect: true)
        XCTAssertEqual(PluginRowSpec.derive(direct, name: "服务").text, "需要独立网络")
        XCTAssertEqual(PluginRowSpec.failureHelp("unknown"), "启动失败")
        // Verify error outputs do not leak obsolete 代理 / 运行环境 wording.
        for text in [
            NodeParseError.empty.description,
            NodeParseError.subscriptionOrWebpage.description,
            NodeParseError.multipleLinks.description,
            NodeCheckError.unstableIP(["198.51.100.1", "198.51.100.2"]).description,
            NodeCheckError.reservedExit("198.18.0.1").description,
            AccountBackupCoordinator.BackupError.corruptSecret("bad").description,
            ProvisioningError.invalidStaging.errorDescription ?? "",
            ProvisioningError.invalidComponents.errorDescription ?? "",
            ComponentDownloader.Failure.invalidSize.errorDescription ?? "",
        ] {
            XCTAssertFalse(text.contains("代理"), text)
            XCTAssertFalse(text.contains("运行环境"), text)
        }
    }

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

    func testMissingBundledManifestShowsAReadableSetupFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-v014-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let setup = BaseSetup(store: AccountStore(paths: paths), claudeCache: ClaudeCache(paths: paths)) { _ in }
        setup.start()
        guard case .failed(let message, _) = setup.state else { return XCTFail("Missing manifest was accepted") }
        XCTAssertTrue(message.contains("请重新安装 cchouse"))
    }

    // MARK: #9 In-app updater row (Sparkle 2)

    func testSourceLintUpdateRowWiresButtonsAndAutomaticToggles() throws {
        XCTAssertEqual(PreferencesSheet.updateSubtitle(.availableDefault, current: "0.1.30"),
                       "当前版本 0.1.30 · 每天自动检查")
        XCTAssertEqual(PreferencesSheet.updateSubtitle(
            AppUpdatePresentation(availability: .available, canCheckForUpdates: true,
                                  automaticallyChecksForUpdates: true, automaticallyDownloadsUpdates: false,
                                  pendingReminderVersion: "0.1.32"),
            current: "0.1.30"), "有新版本 0.1.32")
        XCTAssertEqual(PreferencesSheet.updateSubtitle(
            AppUpdatePresentation(availability: .unavailable(.devBuild), canCheckForUpdates: false,
                                  automaticallyChecksForUpdates: false, automaticallyDownloadsUpdates: false),
            current: "0.1.30-dev"), "当前版本 0.1.30-dev · 开发版不检查更新")
        let src = try source("UI/PreferencesSheet.swift")
        let row = try XCTUnwrap(src.components(separatedBy: "private var updateRow").last?
            .components(separatedBy: "private var usageRow").first)
        XCTAssertTrue(row.contains("Button(\"查看更新\") { model.updater.openPendingReminder() }"))
        XCTAssertTrue(row.contains("Button(\"检查更新\") { model.updater.checkForUpdates() }"))
        XCTAssertTrue(row.contains("Toggle(Self.autoCheckTitle, isOn: autoCheckBinding)"))
        XCTAssertTrue(row.contains("Toggle(Self.autoDownloadTitle, isOn: autoDownloadBinding)"))
        XCTAssertTrue(row.contains(".disabled(!state.autoDownloadEnabled)"))
    }

    // MARK: #10 sidebar accounts in the accessibility tree

    func testSidebarRowAccessibilityLabelAndTraits() {
        XCTAssertEqual(SidebarRow.accessibilityLabel(name: "工作号", status: "东京 · 已关机"), "工作号，东京 · 已关机")
        XCTAssertEqual(SidebarRow.accessibilityTraits(active: true), [.isButton, .isSelected])
        XCTAssertEqual(SidebarRow.accessibilityTraits(active: false), [.isButton])
        XCTAssertEqual(SidebarRow.accessibilityIdentifier(AccountID("cc01")!), "sidebar.account.cc01")
    }

    func testSourceLintSidebarRowIsANativeButton() throws {
        let src = try source("UI/RootView.swift")
        let sidebar = try XCTUnwrap(src.components(separatedBy: "struct SidebarView: View").last?
            .components(separatedBy: "struct SidebarRow: View").first)
        XCTAssertFalse(sidebar.contains("List(selection: $model.selectedID)"))
        XCTAssertTrue(sidebar.contains("if extensions.hasRows"), "No empty extension header, divider or settings button")
        XCTAssertTrue(sidebar.contains(".accessibilityAddTraits(selected ? .isSelected : [])"))
        XCTAssertTrue(sidebar.contains(".onKeyPress(keys: [.upArrow, .downArrow])"), "Retain arrow-key navigation")
        XCTAssertTrue(sidebar.contains("SidebarItemStyle(selected: selected, keyboardFocused:"))
        XCTAssertTrue(sidebar.contains("Button {"), "Native workspace buttons")
        XCTAssertTrue(sidebar.contains("presentGlobalSheet(.extensions)"))
        XCTAssertTrue(sidebar.contains("presentGlobalSheet(.preferences)"))
        XCTAssertTrue(sidebar.contains(".listStyle(.sidebar)"))
        let row = try XCTUnwrap(src.components(separatedBy: "struct SidebarRow: View").last?
            .components(separatedBy: "struct WorkspaceView").first)
        XCTAssertFalse(row.contains(".onTapGesture"))
        XCTAssertTrue(row.contains(".accessibilityLabel(Self.accessibilityLabel("))
        XCTAssertTrue(row.contains(".accessibilityAddTraits(Self.accessibilityTraits(active: active))"))
        XCTAssertTrue(row.contains(".accessibilityIdentifier(Self.accessibilityIdentifier(rt.id))"))
    }


    // MARK: #11 first-run Claude Code hint (frozen off: docs/ux/README.md §4 「终端登录指引条」)

    func testFirstRunHintSaysWhatToPress() {
        let hint = ClaudeLoginGuide.firstRun
        for word in ["首次运行 Claude Code", "回车", "默认主题", "Claude 订阅账号", "内置浏览器", "自动打开"] {
            XCTAssertTrue(hint.contains(word), word)
        }
        for word in jargon { XCTAssertFalse(hint.contains(word), word) }
    }

    func testSourceLintNoLoginGuideOnTheReadyPageOrAboveTheTerminal() throws {
        let sheet = try source("UI/NodeSheet.swift")
        let ready = try XCTUnwrap(sheet.components(separatedBy: "case .ready(let id):").dropFirst().first?
            .components(separatedBy: "private var nodeFields").first)
        XCTAssertFalse(ready.contains("ClaudeLoginGuide"), "新建账号完成页: title + two buttons only")
        let tabs = try source("UI/Tabs.swift")
        let terminal = try XCTUnwrap(tabs.components(separatedBy: "struct TerminalTabView: View").last?
            .components(separatedBy: "struct TerminalDirectoryMenu").first)
        XCTAssertFalse(terminal.contains("ClaudeLoginGuide"), "no banner above the terminal")
        XCTAssertFalse(terminal.contains("内置终端"))
    }

    func testStaleBrowserNoticeDoesNotStartStoppedAccount() throws {
        let (model, rt, root) = try makeModel()
        defer { dispose(model, root) }
        model.selectedID = rt.id
        model.tab = .browser
        rt.browserOpened = true
        model.returnToTerminal(from: rt)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertEqual(model.tab, .browser)
        model.dismissBrowserOpened(rt)
        XCTAssertFalse(rt.browserOpened)
        XCTAssertNil(model.toast)
    }
}

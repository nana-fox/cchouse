import CCHCore
import XCTest
@testable import CCHouseKit

/// Issue #6: 偏好设置 → 运行环境 while a download / install runs; the progress sheet can be closed
/// (work continues in the background) and its hint / cancel button match the current phase.
@MainActor
final class Issue6BaseSetupTests: XCTestCase {
    private typealias Phase = BaseSetup.Phase

    private func source(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/\(path)").standardizedFileURL, encoding: .utf8)
    }

    // MARK: phases

    func testInstallStepsMapToTheirOwnPhase() {
        XCTAssertEqual(BaseSetup.phase(of: .hashing(0.3)), .hashing)
        XCTAssertEqual(BaseSetup.phase(of: .extracting(0.3)), .extracting)
        XCTAssertEqual(BaseSetup.phase(of: .copying), .copying)
        XCTAssertEqual(BaseSetup.phase(of: .verifying(0.3)), .verifying)
        XCTAssertEqual(BaseSetup.phase(of: .installing), .installing)
        XCTAssertTrue(Phase.connecting.isDownload)
        XCTAssertTrue(Phase.downloading.isDownload)
        for p in [Phase.hashing, .extracting, .copying, .verifying, .installing, .preparing, .cancelling, .idle] {
            XCTAssertFalse(p.isDownload, "\(p)")
        }
    }

    /// A real download start: the setup reports it is connecting, and cancelling returns to idle.
    func testStartDownloadIsConnectingPhase() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-issue6-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = BaseSetup(store: AccountStore(paths: CCHPaths(root: root))) { _ in }
        XCTAssertEqual(setup.phase, .idle)
        setup.url = "https://127.0.0.1:9/cchouse-base.tar.zst"
        setup.sha256 = ""
        setup.startDownload(resume: false)
        XCTAssertTrue(setup.isWorking)
        XCTAssertEqual(setup.phase, .connecting)
        XCTAssertEqual(setup.phase.statusText, "正在下载")
        setup.cancel()
        XCTAssertFalse(setup.isWorking)
        XCTAssertEqual(setup.phase, .idle)
    }

    // MARK: 偏好设置 → 运行环境

    func testSettingsRowShowsTheRunningPhase() {
        XCTAssertEqual(Phase.connecting.statusText, "正在下载")
        XCTAssertEqual(Phase.downloading.statusText, "正在下载")
        XCTAssertEqual(Phase.hashing.statusText, "正在校验")
        XCTAssertEqual(Phase.verifying.statusText, "正在校验")
        XCTAssertEqual(Phase.extracting.statusText, "正在解压")
        XCTAssertEqual(Phase.copying.statusText, "正在复制")
        XCTAssertEqual(Phase.installing.statusText, "正在安装")
        XCTAssertEqual(Phase.cancelling.statusText, "正在取消")
        XCTAssertNil(Phase.idle.statusText)

        // Not installed, downloading: the row says so and offers the progress, not 「准备…」.
        XCTAssertEqual(BaseSetup.settingsSubtitle(phase: .downloading, baseAvailable: false, baseVersion: nil), "正在下载")
        XCTAssertEqual(BaseSetup.settingsSubtitle(phase: .extracting, baseAvailable: false, baseVersion: nil), "正在解压")
        XCTAssertEqual(BaseSetup.settingsSubtitle(phase: .idle, baseAvailable: false, baseVersion: nil), "未安装")
        XCTAssertEqual(BaseSetup.settingsSubtitle(phase: .idle, baseAvailable: true, baseVersion: "0.1.3"), "0.1.3")
        XCTAssertEqual(BaseSetup.settingsSubtitle(phase: .idle, baseAvailable: true, baseVersion: nil), "未知版本")

        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .downloading, baseAvailable: false, baseNeedsSetup: true), "查看进度")
        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .verifying, baseAvailable: true, baseNeedsSetup: false), "查看进度")
        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .idle, baseAvailable: false, baseNeedsSetup: true), "准备…")
        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .idle, baseAvailable: true, baseNeedsSetup: true), "更新…")
        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .idle, baseAvailable: true, baseNeedsSetup: false), "重新安装…")
    }

    /// The preferences sheet re-renders on the setup's own changes (it used to observe AppModel only).
    func testPreferencesObservesBaseSetup() throws {
        let src = try source("UI/NodeSheet.swift")
        XCTAssertTrue(src.contains("@ObservedObject var setup: BaseSetup"))
        XCTAssertTrue(src.contains("BaseSetup.settingsButtonTitle("))
        XCTAssertTrue(src.contains("BaseSetup.settingsSubtitle("))
        let root = try source("UI/RootView.swift")
        XCTAssertTrue(root.contains("PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache)"))
        XCTAssertTrue(src.contains("@ObservedObject var claudeCache: ClaudeCache"))
    }

    /// 偏好设置 → Claude Code: version when downloaded, the host-network hint when not, live progress while working.
    func testClaudeCodeSettingsSubtitle() {
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.idle, installed: "2.1.334"), "2.1.334")
        XCTAssertTrue(PreferencesSheet.claudeSubtitle(.idle, installed: nil).contains("不消耗节点流量"))
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.working(title: "正在下载", detail: "12 / 140 MB", fraction: 0.1), installed: nil),
                       "正在下载 · 12 / 140 MB")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.working(title: "正在校验", detail: nil, fraction: nil), installed: "2.1.334"), "正在校验")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.failed("网络不可用", detail: nil), installed: nil), "网络不可用")
    }

    // MARK: progress sheet

    func testProgressHintAndCancelMatchThePhase() {
        for p in [Phase.connecting, .downloading] {
            XCTAssertTrue(p.footnote.contains("断点"), "\(p)")
            XCTAssertTrue(p.footnote.contains("后台"), "\(p)")
            XCTAssertEqual(p.cancelTitle, "取消下载")
            XCTAssertTrue(p.canCancel)
        }
        for p in [Phase.preparing, .hashing, .extracting, .copying, .verifying, .installing] {
            XCTAssertFalse(p.footnote.contains("断点"), "\(p)")
            XCTAssertTrue(p.footnote.contains("不会改动现有数据"), "\(p)")
            XCTAssertTrue(p.footnote.contains("回滚"), "\(p)")
            XCTAssertEqual(p.cancelTitle, "取消")
            XCTAssertTrue(p.canCancel)
        }
        XCTAssertTrue(Phase.cancelling.footnote.contains("清理临时文件"))
        XCTAssertFalse(Phase.cancelling.footnote.contains("断点"))
        XCTAssertFalse(Phase.cancelling.canCancel)
    }

    /// Close button / Esc dismiss the sheet while work runs; cancel is a separate, Esc-free button.
    func testProgressSheetCanBeClosedWhileWorking() throws {
        let src = try source("UI/BaseSetupView.swift")
        XCTAssertFalse(src.contains(".interactiveDismissDisabled(setup.isWorking)"))
        XCTAssertFalse(src.contains(".disabled(setup.isWorking)"))
        XCTAssertTrue(src.contains(".keyboardShortcut(.cancelAction)"))
        XCTAssertEqual(src.components(separatedBy: ".keyboardShortcut(.cancelAction)").count - 1, 1, "only the close button takes Esc")
        XCTAssertTrue(src.contains("phase.cancelTitle"))
        XCTAssertTrue(src.contains("phase.footnote"))
        XCTAssertFalse(src.contains("完成校验前不会改动现有数据；中途取消或断网，可稍后从断点继续。"))
    }
}

import CCHCore
import XCTest
@testable import CCHouseKit

/// Issue #6: 偏好设置 → 运行环境 while a download / install runs; the progress sheet can be closed
/// (work continues in the background) and its hint / cancel button match the current phase.
@MainActor
final class Issue6BaseSetupTests: XCTestCase {
    private typealias Phase = BaseSetup.Phase

    // Source lint for wiring and terminology.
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

    // MARK: Issue #52: the screen right after 「取消」

    /// The first screen as BaseSetupView derives it from a live BaseSetup (no runtime yet).
    private func firstScreen(_ setup: BaseSetup) -> SetupScreenSpec {
        var facts = BaseSetupView.Facts(baseAvailable: false, baseOutdated: false)
        facts.base = setup.state
        facts.phase = setup.phase
        facts.baseCancelled = setup.baseCancelled
        return SetupScreenSpec.derive(facts.snapshot(.page))
    }

    /// Cancelling the first automatic download says it is paused and what the button does next;
    /// starting again clears it and the frozen 「正在准备 cchouse」 is back.
    func testIssue52CancelledDownloadShowsPausedScreen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-issue52-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let setup = BaseSetup(store: AccountStore(paths: paths)) { _ in }
        setup.url = "https://127.0.0.1:9/cchouse-base.tar.zst"
        setup.sha256 = ""
        XCTAssertFalse(setup.baseCancelled)

        setup.startDownload(resume: false)
        XCTAssertEqual(firstScreen(setup).title, "正在准备 cchouse")
        setup.cancel()
        XCTAssertTrue(setup.baseCancelled)
        let paused = firstScreen(setup)
        XCTAssertEqual(paused.title, "运行环境下载已暂停")
        XCTAssertFalse(paused.newAccountEnabled)
        XCTAssertEqual(paused.autoAction, .none, "a paused download is not restarted on its own")

        // No resume point after the cancel: the button starts over.
        XCTAssertNil(setup.resumable)
        XCTAssertEqual(paused.primaryTitle(resumable: false, failed: false, cancelled: setup.baseCancelled), "重新下载")
        // The resume point arrives (URLSession hands it over after the cancel): the button continues.
        try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: true)
        try BaseResume(url: setup.url, expectedSHA256: nil, resumeData: Data("resume".utf8), receivedBytes: 1 << 20)
            .save(runDir: paths.runDir)
        XCTAssertNotNil(setup.resumable)
        XCTAssertEqual(paused.primaryTitle(resumable: setup.resumable != nil, failed: false, cancelled: setup.baseCancelled), "继续下载")

        setup.startDownload(resume: false)
        XCTAssertFalse(setup.baseCancelled)
        XCTAssertEqual(firstScreen(setup).title, "正在准备 cchouse")
        setup.cancel()
    }

    /// The paused title never replaces the update titles, the failure screen or the Claude Code step.
    func testIssue52PausedTitleLeavesOtherScreensAlone() {
        var outdated = BaseSetupView.Facts(baseAvailable: true, baseOutdated: true)
        outdated.baseCancelled = true
        XCTAssertEqual(SetupScreenSpec.derive(outdated.snapshot(.page)).title, "需要更新运行环境")
        var update = BaseSetupView.Facts(baseAvailable: true, baseOutdated: false, baseUpdateAvailable: true, claudeInstalled: true)
        update.baseCancelled = true
        XCTAssertEqual(SetupScreenSpec.derive(update.snapshot(.page)).title, "更新运行环境")
        var failed = BaseSetupView.Facts(baseAvailable: false, baseOutdated: false)
        failed.baseCancelled = true
        failed.base = .failed("运行环境下载失败", detail: nil)
        XCTAssertEqual(SetupScreenSpec.derive(failed.snapshot(.page)).title, "正在准备 cchouse")
        let fresh = SetupScreenSpec.derive(BaseSetupView.Facts(baseAvailable: false, baseOutdated: false).snapshot(.page))
        XCTAssertEqual(fresh.title, "正在准备 cchouse")
        XCTAssertEqual(fresh.primaryTitle(resumable: false, failed: false), "下载")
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

        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .downloading, baseAvailable: false, baseNeedsSetup: true), "进度")
        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .verifying, baseAvailable: true, baseNeedsSetup: false), "进度")
        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .idle, baseAvailable: false, baseNeedsSetup: true), "安装")
        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .idle, baseAvailable: true, baseNeedsSetup: true), "更新")
        XCTAssertNil(BaseSetup.settingsButtonTitle(phase: .idle, baseAvailable: true, baseNeedsSetup: false), "ready: no 重新安装")
    }

    /// The preferences sheet re-renders on the setup's own changes (it used to observe AppModel only).
    func testSourceLintPreferencesObservesBaseSetup() throws {
        let src = try source("UI/NodeSheet.swift")
        XCTAssertTrue(src.contains("@ObservedObject var setup: BaseSetup"))
        XCTAssertTrue(src.contains("BaseSetup.settingsButtonTitle("))
        XCTAssertTrue(src.contains("BaseSetup.settingsSubtitle("))
        let root = try source("UI/RootView.swift")
        XCTAssertTrue(root.contains("PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache)"))
        XCTAssertTrue(src.contains("@ObservedObject var claudeCache: ClaudeCache"))
    }

    /// 偏好设置 → Claude Code: version when downloaded, 「未下载」 when not, live progress while working.
    func testClaudeCodeSettingsSubtitle() {
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.idle, installed: "2.1.334"), "2.1.334")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.idle, installed: nil), "未下载")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.working(title: "正在下载", detail: "12 / 140 MB", fraction: 0.1), installed: nil),
                       "正在下载 · 12 / 140 MB")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.working(title: "正在校验", detail: nil, fraction: nil), installed: "2.1.334"), "正在校验")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.failed("网络不可用", detail: nil), installed: nil), "网络不可用")
    }

    // MARK: progress sheet

    /// One 「取消」 for every phase; the line under the bar is the download's quantity or one short status.
    func testProgressStatusAndCancelMatchThePhase() {
        for p in [Phase.connecting, .downloading, .preparing, .hashing, .extracting, .copying, .verifying, .installing] {
            XCTAssertTrue(p.canCancel, "\(p)")
        }
        XCTAssertFalse(Phase.cancelling.canCancel)
        XCTAssertEqual(SetupScreenSpec.cancelTitle, "取消")
        XCTAssertEqual(BaseSetupView.progressStatus(title: "正在下载运行环境", detail: "312.4 / 820.0 MB · 6.3 MB/s"),
                       "312.4 / 820.0 MB · 6.3 MB/s")
        XCTAssertEqual(BaseSetupView.progressStatus(title: "正在连接…", detail: nil), "正在下载…")
        XCTAssertEqual(BaseSetupView.progressStatus(title: "正在校验下载的文件", detail: "37%"), "正在安装…")
        XCTAssertEqual(BaseSetupView.progressStatus(title: "正在解压并校验 Claude Code", detail: "2.1.334"), "正在安装…")
        XCTAssertEqual(BaseSetupView.progressStatus(title: "正在取消…", detail: nil), "正在取消…")
    }

    /// Close button / Esc dismiss the sheet while work runs; cancel is a separate, Esc-free button.
    func testSourceLintProgressSheetCanBeClosedWhileWorking() throws {
        let src = try source("UI/BaseSetupView.swift")
        XCTAssertFalse(src.contains(".interactiveDismissDisabled(setup.isWorking)"))
        XCTAssertFalse(src.contains(".disabled(setup.isWorking)"))
        XCTAssertTrue(src.contains(".keyboardShortcut(.cancelAction)"))
        XCTAssertEqual(src.components(separatedBy: ".keyboardShortcut(.cancelAction)").count - 1, 1, "only the close button takes Esc")
        XCTAssertTrue(src.contains("SetupScreenSpec.cancelTitle"))
        // No footnotes at all: nothing on the page can say 「关闭此窗口」 (AGENTS.md UI §3).
        for gone in ["关闭此窗口", "断点继续", "不会改动现有数据", "SetupSteps", "intro"] {
            XCTAssertFalse(src.contains(gone), gone)
        }
    }
}

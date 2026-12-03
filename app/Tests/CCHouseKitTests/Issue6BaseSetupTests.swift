import CCHCore
import CryptoKit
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

    // MARK: Issue #24 / #52: a download the user stopped stays paused

    private let pauseURL = "https://127.0.0.1:9/cchouse-base.tar.zst"
    private var roots: [URL] = []

    override func tearDown() {
        for r in roots { try? FileManager.default.removeItem(at: r) }
        roots = []
        super.tearDown()
    }

    private func makeRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-issue24-\(UUID().uuidString)")
        roots.append(root)
        return root
    }

    /// A BaseSetup on `root` as AppModel builds it at launch (same data root = "after a relaunch").
    private func launch(_ root: URL, onInstalled: @escaping (BaseManifest.Release) -> Void = { _ in }) -> BaseSetup {
        let setup = BaseSetup(store: AccountStore(paths: CCHPaths(root: root)), onInstalled: onInstalled)
        setup.url = pauseURL
        setup.sha256 = ""
        return setup
    }

    private func runDir(_ root: URL) -> URL { CCHPaths(root: root).runDir }

    private func resumePoint(bytes: Int64 = 42 << 20) throws -> BaseResume {
        let data = try PropertyListSerialization.data(fromPropertyList: ["NSURLSessionResumeBytesReceived": bytes],
                                                      format: .binary, options: 0)
        return BaseResume(url: pauseURL, expectedSHA256: nil, resumeData: data, receivedBytes: bytes)
    }

    /// The setup screen as BaseSetupView derives it from a live BaseSetup (no runtime yet).
    private func screen(_ setup: BaseSetup, _ surface: Surface = .page) -> SetupScreenSpec {
        var facts = BaseSetupView.Facts(baseAvailable: false, baseOutdated: false)
        facts.hasDownloadProblem = setup.downloadProblem != nil
        facts.base = setup.state
        facts.phase = setup.phase
        facts.downloadPaused = setup.downloadPaused
        return SetupScreenSpec.derive(facts.snapshot(surface))
    }

    private func button(_ setup: BaseSetup, _ surface: Surface = .page) -> String {
        screen(setup, surface).primaryTitle(resumable: setup.resumable != nil, failed: setup.state != .idle && !setup.isWorking)
    }

    private func workingTitle(_ setup: BaseSetup) -> String? {
        if case .working(let title, _, _) = setup.state { return title }
        return nil
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 30, _ done: @escaping @MainActor () -> Bool) {
        let reached = expectation(description: what)
        let poll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated { if done() { reached.fulfill() } }
        }
        wait(for: [reached], timeout: timeout)
        poll.invalidate()
    }

    /// Cancelled while still connecting (no resume data): paused at once, 「重新下载」, and a relaunch keeps it paused.
    func testIssue24CancelWhileConnectingStaysPausedAcrossRelaunch() throws {
        let root = makeRoot()
        let first = launch(root)
        XCTAssertFalse(first.downloadPaused)
        XCTAssertEqual(screen(first).autoAction, .downloadBase, "a fresh data root still prepares by itself")
        first.startDownload(resume: true)
        XCTAssertEqual(first.phase, .connecting)
        XCTAssertEqual(screen(first).title, "正在准备 cchouse")
        first.cancel()
        XCTAssertTrue(first.downloadPaused, "recorded synchronously, without waiting for resume data")
        XCTAssertEqual(screen(first).title, "运行环境下载已暂停")
        XCTAssertEqual(screen(first).autoAction, .none)
        XCTAssertFalse(screen(first).newAccountEnabled)
        XCTAssertEqual(button(first), "重新下载")

        let marker = BaseDownloadPause.file(runDir: runDir(root))
        var st = stat()
        XCTAssertEqual(stat(marker.path, &st), 0, "persisted under the data root's run/")
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        BaseInstaller.cleanLeftovers(runDir: runDir(root)) // what AppModel does at launch
        XCTAssertTrue(BaseDownloadPause.isMarked(runDir: runDir(root)), "not swept as a partial download")

        let relaunched = launch(root)
        XCTAssertTrue(relaunched.downloadPaused)
        XCTAssertEqual(screen(relaunched).title, "运行环境下载已暂停")
        XCTAssertEqual(screen(relaunched).autoAction, .none, "a relaunch never undoes the user's cancel")
        XCTAssertEqual(button(relaunched), "重新下载")
        XCTAssertFalse(launch(makeRoot()).downloadPaused, "per data root, never global")
    }

    /// Cancelled with a resume point (it arrives after cancel() returned): 「继续下载」, before and after a relaunch;
    /// the user's 「继续下载」 clears the pause and a second cancel pauses again.
    func testIssue24CancelWithResumePointOffersContinue() throws {
        let root = makeRoot()
        let first = launch(root)
        first.startDownload(resume: true)
        let generation = first.downloadGeneration
        first.cancel()
        first.resumeDataArrived(try resumePoint(), generation: generation)
        XCTAssertEqual(first.resumable?.receivedBytes, 42 << 20)
        XCTAssertTrue(first.downloadPaused)
        XCTAssertEqual(button(first), "继续下载")

        let relaunched = launch(root)
        XCTAssertEqual(screen(relaunched).title, "运行环境下载已暂停")
        XCTAssertEqual(screen(relaunched).autoAction, .none)
        XCTAssertEqual(button(relaunched), "继续下载")
        XCTAssertEqual(button(relaunched, .sheet), "继续下载")

        relaunched.startDownload(resume: true) // 「继续下载」
        XCTAssertFalse(relaunched.downloadPaused)
        XCTAssertFalse(BaseDownloadPause.isMarked(runDir: runDir(root)))
        XCTAssertEqual(workingTitle(relaunched), "正在继续下载…")
        relaunched.cancel()
        XCTAssertTrue(BaseDownloadPause.isMarked(runDir: runDir(root)), "cancelling again pauses again")
    }

    /// Discarding the resume point keeps the pause (nothing starts by itself) and the button becomes 「重新下载」;
    /// resume data the stopped transfer hands over afterwards must not write the point back.
    func testIssue24DiscardedResumePointIsNotWrittenBackByALateCallback() throws {
        let root = makeRoot()
        let setup = launch(root)
        setup.startDownload(resume: true)
        let generation = setup.downloadGeneration
        setup.cancel()
        setup.resumeDataArrived(try resumePoint(), generation: generation)
        XCTAssertNotNil(setup.resumable)
        setup.discardResume()
        setup.resumeDataArrived(try resumePoint(bytes: 7 << 20), generation: generation)
        XCTAssertNil(BaseResume.load(runDir: runDir(root)), "late callback of a discarded transfer")
        XCTAssertTrue(setup.downloadPaused)
        XCTAssertEqual(screen(setup).title, "运行环境下载已暂停")
        XCTAssertEqual(button(setup), "重新下载")
    }

    /// A stopped transfer's late resume data never replaces the running download's point.
    func testIssue24LateResumeDataOfAnEarlierTransferIsIgnored() throws {
        let root = makeRoot()
        let setup = launch(root)
        setup.startDownload(resume: false)
        let stale = setup.downloadGeneration
        setup.cancel()
        setup.startDownload(resume: false) // 「重新下载」
        XCTAssertNotEqual(setup.downloadGeneration, stale)
        setup.resumeDataArrived(try resumePoint(), generation: stale)
        XCTAssertNil(BaseResume.load(runDir: runDir(root)))
        XCTAssertFalse(setup.downloadPaused)
        setup.cancel()
    }

    /// A network error is not a cancel: no pause, and the next launch prepares by itself again.
    func testIssue24NetworkFailureStillAutoResumes() throws {
        let root = makeRoot()
        let first = launch(root)
        first.startDownload(resume: true)
        waitUntil("download fails") { if case .failed = first.state { return true }; return false }
        XCTAssertFalse(first.downloadPaused)
        XCTAssertFalse(BaseDownloadPause.isMarked(runDir: runDir(root)))
        XCTAssertEqual(screen(first).title, "正在准备 cchouse")

        // A resume point left by a lost connection (or a crash) still continues by itself on the next launch.
        try resumePoint().save(runDir: runDir(root))
        let relaunched = launch(root)
        XCTAssertFalse(relaunched.downloadPaused)
        XCTAssertEqual(screen(relaunched).autoAction, .downloadBase)
        relaunched.startDownload(resume: true) // what the page's auto action runs
        XCTAssertEqual(workingTitle(relaunched), "正在继续下载…")
        relaunched.cancel()
    }

    /// Cancelling an install rolls it back: that is not a paused download.
    func testIssue52CancelledInstallIsNotPaused() throws {
        let root = makeRoot()
        let src = makeRoot()
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let setup = launch(root)
        setup.importItem(src)
        XCTAssertTrue(setup.isWorking)
        setup.cancel()
        XCTAssertFalse(setup.downloadPaused)
        waitUntil("install returns") { !setup.isWorking }
        XCTAssertFalse(setup.downloadPaused)
        XCTAssertFalse(BaseDownloadPause.isMarked(runDir: runDir(root)))
        XCTAssertNotEqual(screen(setup).title, "运行环境下载已暂停")
    }

    /// A finished install (a real folder import of a tiny stand-in base) ends the pause.
    func testIssue24InstallClearsThePause() throws {
        let root = makeRoot()
        try DataLayout.prepare(root)
        let paused = launch(root)
        paused.startDownload(resume: true)
        paused.cancel()
        XCTAssertTrue(paused.downloadPaused)

        let src = makeRoot().appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let disk = Data(repeating: 7, count: 64 * 1024), efi = Data("efi".utf8)
        try disk.write(to: src.appendingPathComponent(BaseInstaller.diskName))
        try efi.write(to: src.appendingPathComponent(BaseInstaller.efiName))
        let hex: (Data) -> String = { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
        let manifest: [String: Any] = [
            "name": "debian13-arm64", "version": "issue24", "capabilities": BaseManifest.required.map(\.rawValue).sorted(),
            "disk": ["sha256": hex(disk), "size_bytes": disk.count], "efi": ["sha256": hex(efi)],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: src.appendingPathComponent(BaseInstaller.manifestName))

        var installed: String?
        let done = expectation(description: "installed")
        let importing = launch(root) { installed = $0.version; done.fulfill() }
        XCTAssertTrue(importing.downloadPaused)
        importing.importItem(src)
        wait(for: [done], timeout: 60)
        XCTAssertEqual(installed, "issue24")
        XCTAssertFalse(importing.downloadPaused)
        XCTAssertFalse(BaseDownloadPause.isMarked(runDir: runDir(root)))
    }

    /// The page and the 运行环境 sheet show the same pause; only the page ever starts by itself.
    func testIssue52PausedOnBothSurfaces() throws {
        let setup = launch(makeRoot())
        setup.startDownload(resume: false)
        setup.cancel()
        for surface in Surface.allCases {
            XCTAssertEqual(screen(setup, surface).title, "运行环境下载已暂停", surface.rawValue)
            XCTAssertEqual(screen(setup, surface).autoAction, .none, surface.rawValue)
            XCTAssertFalse(screen(setup, surface).newAccountEnabled, surface.rawValue)
            XCTAssertEqual(button(setup, surface), "重新下载", surface.rawValue)
        }
        // Outdated / optional update / Claude Code keep their own titles and buttons.
        var outdated = BaseSetupView.Facts(baseAvailable: true, baseOutdated: true)
        outdated.downloadPaused = true
        XCTAssertEqual(SetupScreenSpec.derive(outdated.snapshot(.page)).title, "需要更新运行环境")
        var update = BaseSetupView.Facts(baseAvailable: true, baseOutdated: false, baseUpdateAvailable: true, claudeInstalled: true)
        update.downloadPaused = true
        let updateSheet = SetupScreenSpec.derive(update.snapshot(.sheet, runtimeRequested: true))
        XCTAssertEqual(updateSheet.title, "更新运行环境")
        XCTAssertEqual(updateSheet.primaryTitle(resumable: false, failed: false), "更新")
    }

    func testIssue24PauseIsNotKeptInUserDefaults() throws {
        XCTAssertFalse(try source("BaseSetup.swift").contains("UserDefaults"))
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

import AppKit
import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

/// docs/ux (L3): offscreen layout checks of the real SwiftUI views on every `swift test`, and — with
/// `CCH_UPDATE_SHOTS=1` — the PNG snapshots in docs/ux/shots/ that docs/ux/preview.html shows.
@MainActor
final class UXSnapshotTests: XCTestCase {
    /// Tallest a sheet may get before the window (and a 13" screen) starts cutting it off.
    private static let sheetLimit: CGFloat = 700
    /// The main area beside the sidebar at the window's minimum size (RootView: 940 × 600).
    private static let pageCanvas = CGSize(width: 720, height: 600)

    private static var shotsDir: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../docs/ux/shots").standardizedFileURL
    }
    private var updatingShots: Bool { ProcessInfo.processInfo.environment["CCH_UPDATE_SHOTS"] == "1" }

    // MARK: fixtures

    /// Short root under /tmp: control.sock must fit a unix socket path. `readyBase`: an installed runtime
    /// environment with every required capability (empty placeholder files), so 新建账号 can create.
    private func makeModel(readyBase: Bool = false, outdatedBase: Bool = false, account: AccountConfig? = nil) throws -> (AppModel, URL) {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cchux-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        if let account { try store.save(account) }
        if readyBase || outdatedBase {
            let fm = FileManager.default
            for file in [paths.baseDisk, paths.baseEFI, paths.baseManifest] {
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            try Data().write(to: paths.baseDisk)
            try Data().write(to: paths.baseEFI)
            let capabilities = outdatedBase ? BaseManifest.required.subtracting([.claudeCache]) : BaseManifest.required
            let manifest = ["version": "2026.12.1", "capabilities": capabilities.map(\.rawValue).sorted()] as [String: Any]
            try JSONSerialization.data(withJSONObject: manifest).write(to: paths.baseManifest)
        }
        let model = try AppModel(paths: paths)
        if readyBase { XCTAssertTrue(model.baseAvailable && !model.baseOutdated, "fixture: ready runtime environment") }
        if outdatedBase { XCTAssertTrue(model.baseAvailable && model.baseOutdated, "fixture: outdated runtime environment") }
        return (model, root)
    }

    private func fixtureAccount(_ mode: NetworkMode = .offline) -> AccountConfig {
        AccountConfig(id: AccountID("audit")!, displayName: "示例账号", macAddress: "02:11:22:33:44:55",
                      cpus: 2, memoryMiB: 2048, network: mode, proxy: nil, machineIdB64: "AAAA")
    }

    private func dispose(_ model: AppModel, _ root: URL) {
        model.shutdownControl()
        try? FileManager.default.removeItem(at: root)
    }

    private func host<V: View>(_ view: V, model: AppModel) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(view.environmentObject(model).environment(\.colorScheme, .light)))
        host.appearance = NSAppearance(named: .aqua)
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func fitting<V: View>(_ view: V, model: AppModel) -> CGSize { host(view, model: model).fittingSize }

    /// 新建账号 on the given tab (NodeSheet's @StateObject takes an autoclosure: the wizard is built first).
    private func nodeSheet(_ model: AppModel, _ mode: NetworkMode, twoHop: Bool = false) -> NodeSheet {
        let w = NodeWizard(model: model, kind: .new, prefill: nil)
        w.netMode = mode
        w.twoHop = twoHop
        return NodeSheet(wizard: w)
    }

    // Source lint checks frozen presentation wiring separately from behavioral tests.
    private func source(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/\(path)").standardizedFileURL, encoding: .utf8)
    }

    private func setupView(_ model: AppModel, _ facts: BaseSetupView.Facts, inSheet: Bool = false,
                           runtimeRequested: Bool = false, otherSourcesOpen: Bool = false) -> BaseSetupView {
        // The shipped official pin, as in a release build (the test bundle has none).
        model.baseSetup.configureOfficialSourceForTesting(url: OfficialBaseFixture.url, sha256: OfficialBaseFixture.sha256,
                                                          sizeMB: OfficialBaseFixture.sizeMB)
        return BaseSetupView(setup: model.baseSetup, claudeCache: model.claudeCache, inSheet: inSheet, runtimeRequested: runtimeRequested,
                             preview: facts, otherSourcesOpen: otherSourcesOpen)
    }

    // The states docs/ux/README.md §2 starts from (progress details in the 已下载 / 总量 MB · 速度 MB/s form).
    private let freshDownloading = BaseSetupView.Facts(
        baseAvailable: false, baseOutdated: false,
        base: .working(title: "正在下载运行环境", detail: DownloadProgress.detail(received: 312_400_000, total: 820_000_000, bytesPerSecond: 6_300_000), fraction: 0.38), phase: .downloading)
    /// Old runtime environment and no Claude Code yet: the update comes first.
    private let outdated = BaseSetupView.Facts(baseAvailable: true, baseOutdated: true, baseVersion: "2026.10.1")
    private let claudeDownloading = BaseSetupView.Facts(
        baseAvailable: true, baseOutdated: false,
        claude: .working(title: "正在下载 Claude Code", detail: DownloadProgress.detail(received: 58_600_000, total: 140_000_000, bytesPerSecond: 4_200_000), fraction: 0.42))
    /// Issue #24/#52: the first download stopped with 「取消」 (no resume point in the fixture).
    private let freshPaused = BaseSetupView.Facts(baseAvailable: false, baseOutdated: false, downloadPaused: true)

    private func spec(_ facts: BaseSetupView.Facts, _ surface: Surface = .page) -> SetupScreenSpec {
        SetupScreenSpec.derive(facts.snapshot(surface))
    }

    // MARK: what the snapshot states show (BaseSetupView → SetupScreenSpec)

    func testOldRuntimeIsUpdatedBeforeClaudeCode() {
        XCTAssertFalse(AppModel.claudeNeedsSetup(baseAvailable: true, baseOutdated: true, claudeInstalled: false, claudeDeferred: false))
        XCTAssertFalse(AppModel.claudeNeedsSetup(baseAvailable: false, baseOutdated: false, claudeInstalled: false, claudeDeferred: false))
        XCTAssertFalse(AppModel.claudeNeedsSetup(baseAvailable: true, baseOutdated: false, claudeInstalled: false, claudeDeferred: true))
        XCTAssertTrue(AppModel.claudeNeedsSetup(baseAvailable: true, baseOutdated: false, claudeInstalled: false, claudeDeferred: false))

        for surface in Surface.allCases {
            XCTAssertFalse(spec(outdated, surface).claudeStep, "\(surface)")
            XCTAssertEqual(spec(outdated, surface).title, "需要更新运行环境", "\(surface)")
        }
        // One title for the whole first setup: the runtime environment, then Claude Code.
        XCTAssertEqual(spec(freshDownloading).title, "正在准备 cchouse")
        // Issue #24/#52: the paused first screen names the pause, does not restart, keeps 新建账号 closed.
        XCTAssertEqual(spec(freshPaused).title, "运行环境下载已暂停")
        XCTAssertFalse(spec(freshPaused).newAccountEnabled)
        XCTAssertEqual(spec(freshPaused).autoAction, .none)
        XCTAssertEqual(spec(freshPaused).primaryTitle(resumable: false, failed: false), "重新下载")
        XCTAssertEqual(spec(freshPaused).primaryTitle(resumable: true, failed: false), "继续下载")
        XCTAssertEqual(spec(claudeDownloading).title, "正在准备 cchouse")
        var installing = claudeDownloading
        installing.base = .working(title: "正在安装…", detail: nil, fraction: 1)
        installing.phase = .installing
        XCTAssertFalse(spec(installing).claudeStep, "the runtime install finishes before step 2 shows")
    }

    func testOfficialCloneDoesNotOfferUpgradeButOlderCloneDoes() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        let shipped: Set<GuestCapability> = [.shareBind, .displayScale, .netmodeDHCP]
        let officialVersion = "13.20261202.1208"
        let manifest: [String: Any] = [
            "version": officialVersion, "capabilities": shipped.map(\.rawValue),
            "disk": ["sha256": "30dedee72b04796535041801c1b71ad3a34eadcdb1ed22f4a5aec2cc69c8bc1d"],
            "efi": ["sha256": String(repeating: "a", count: 64)],
        ]
        let store = AccountStore(paths: CCHPaths(root: root))
        try JSONSerialization.data(withJSONObject: manifest).write(to: store.paths.baseManifest)
        model.refreshBase()
        XCTAssertThrowsError(try ReleaseBaseSmoke.requireOutdatedSource(store), "a compatible official source cannot pass as outdated")
        var config = fixtureAccount()
        config.baseVersion = officialVersion
        config.guestCapabilities = shipped
        try store.save(config)
        XCTAssertFalse(model.upgradeAvailable(AccountRuntime(config: config, store: store)))
        config.baseDiskSHA256 = (manifest["disk"] as? [String: String])?["sha256"]
        XCTAssertFalse(model.upgradeAvailable(AccountRuntime(config: config, store: store)))
        config.baseDiskSHA256 = String(repeating: "a", count: 64)
        XCTAssertTrue(model.upgradeAvailable(AccountRuntime(config: config, store: store)),
                      "a recorded unfamiliar hash must override the legacy version fallback")
        config.baseDiskSHA256 = nil
        config.baseVersion = "13.20261130.0800"
        XCTAssertTrue(model.upgradeAvailable(AccountRuntime(config: config, store: store)))
    }

    func testFailedOptionalRuntimeUpdateKeepsItsOwnRetry() {
        var facts = BaseSetupView.Facts(baseAvailable: true, baseOutdated: false, baseUpdateAvailable: true)
        facts.base = .failed("运行环境下载失败", detail: nil)
        let sheet = SetupScreenSpec.derive(facts.snapshot(.sheet, runtimeRequested: true))
        XCTAssertFalse(sheet.claudeStep)
        XCTAssertEqual(sheet.title, "更新运行环境")
        XCTAssertEqual(sheet.primaryTitle(resumable: false, failed: true), "重试")
        XCTAssertTrue(spec(facts, .page).claudeStep)
        facts.claude = .working(title: "正在下载 Claude Code", detail: nil, fraction: nil)
        XCTAssertFalse(SetupScreenSpec.derive(facts.snapshot(.sheet, runtimeRequested: true)).claudeStep)
    }

    func testBindingConfirmationReflectsSourceAndStoppedVM() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        let store = AccountStore(paths: CCHPaths(root: root))
        let offline = NodeWizard(model: model, kind: .replace(AccountRuntime(config: fixtureAccount(.offline), store: store)), prefill: nil)
        XCTAssertTrue(offline.spec.warning?.contains("离线") == true)
        offline.phase = .passed
        XCTAssertTrue(offline.spec.warning?.contains("单向锁定") == true)
        let host = NodeWizard(model: model, kind: .replace(AccountRuntime(config: fixtureAccount(.hostDirect), store: store)), prefill: nil)
        host.phase = .passed
        XCTAssertTrue(host.spec.warning?.contains("单向锁定") == true)
        XCTAssertEqual(offline.spec.applyTitle, "绑定")
        XCTAssertEqual(host.spec.applyTitle, "绑定")
        XCTAssertEqual(NodeSheetSpec.derive(.init(flavor: .upgrade, netMode: .fixedNode, phase: .passed,
                                                 willRestart: true)).applyTitle, "重启并绑定")
    }

    func testShortBurstIsReportedAfterIdleEvenWithoutPriorRate() {
        var meter = DownloadProgress(at: 0)
        XCTAssertNil(meter.sample(received: 123_456, complete: false, at: 0.1))
        XCTAssertEqual(meter.expireRate(at: 1.2), 0)
        XCTAssertNil(meter.expireRate(at: 2))
        XCTAssertEqual(meter.finishProgress(received: 123_456, totalChanged: true, at: 2), 0)
    }

    func testBindingRoutesThroughImmediateNATDetachmentBeforePublishing() throws {
        var events: [String] = []
        var stopped: (() -> Void)?
        try AccountRuntime.stopForFixedNodeBinding(detach: {
            events.append("detach NAT")
            return true
        }, hardStop: { continuation in
            events.append("hard stop")
            stopped = continuation
        }, afterStop: { events += ["persist fixed mode", "start gateway VM"] })
        XCTAssertEqual(events, ["detach NAT", "hard stop"])
        try XCTUnwrap(stopped)()
        XCTAssertEqual(events, ["detach NAT", "hard stop", "persist fixed mode", "start gateway VM"])

        events.removeAll()
        XCTAssertThrowsError(try AccountRuntime.stopForFixedNodeBinding(detach: { false },
            hardStop: { continuation in events.append("hard stop"); continuation() },
            afterStop: { XCTFail("failed detach must not commit") }))
        XCTAssertEqual(events, ["hard stop"])
    }

    func testConvenienceRunLinkNeverUnlinksAnExistingEntry() throws {
        let root = URL(fileURLWithPath: "/tmp/cch-link-\(UUID().uuidString.prefix(8))")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let outside = root.appendingPathComponent("external")
        let parent = root.appendingPathComponent("link-parent")
        let foreign = root.appendingPathComponent("foreign-run")
        let target = root.appendingPathComponent("instance/run")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideRun = outside.appendingPathComponent("run")
        try fm.createSymbolicLink(at: outsideRun, withDestinationURL: foreign)
        try fm.createSymbolicLink(at: parent, withDestinationURL: outside)
        AccountStore.installConvenienceRunLink(at: parent.appendingPathComponent("run"), target: target)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: outsideRun.path), foreign.path)
        try fm.removeItem(at: outsideRun)
        AccountStore.installConvenienceRunLink(at: parent.appendingPathComponent("run"), target: target)
        XCTAssertThrowsError(try fm.destinationOfSymbolicLink(atPath: outsideRun.path))
        AccountStore.installConvenienceRunLink(at: outsideRun, target: target)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: outsideRun.path), target.path)
        AccountStore.installConvenienceRunLink(at: outsideRun, target: foreign)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: outsideRun.path), target.path)
    }

    func testSmokeFixturesExerciseRealSparseAndExistingAccountFiles() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        let store = AccountStore(paths: CCHPaths(root: root))
        try ReleaseBaseSmoke.seedOutdatedBase(store)
        XCTAssertNoThrow(try ReleaseBaseSmoke.requireOutdatedSource(store))
        var statBuffer = stat()
        XCTAssertEqual(stat(store.paths.baseDisk.path, &statBuffer), 0)
        XCTAssertEqual(statBuffer.st_size, 64 << 20)
        XCTAssertLessThan(statBuffer.st_blocks * 512, statBuffer.st_size)
        // Temporarily supply the new capability for the format/hash verifier, then check it accepts
        // the fixture by size and digest through the same production verification path.
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.paths.baseManifest)) as? [String: Any])
        manifest["capabilities"] = BaseManifest.required.map(\.rawValue)
        try JSONSerialization.data(withJSONObject: manifest).write(to: store.paths.baseManifest)
        XCTAssertEqual(try BaseInstaller(store: store).verify(store.paths.baseDir) { _ in }.diskSize, 64 << 20)
    }

    func testDownloadProgressHasIdleAndCompletionReports() throws {
        var stalled = DownloadProgress(at: 0)
        XCTAssertEqual(stalled.sample(received: 1_000_000, complete: false, at: 0.5), 2_000_000)
        XCTAssertNil(stalled.expireRate(at: 1.49))
        XCTAssertEqual(stalled.expireRate(at: 1.5), 0)
        XCTAssertNil(stalled.expireRate(at: 2))
        var fast = DownloadProgress(at: 0)
        XCTAssertNil(fast.sample(received: 1_000_000, complete: false, at: 0.1))
        XCTAssertEqual(fast.finishProgress(received: 1_000_000, at: 0.2), 5_000_000)
    }

    func testConvenienceRunLinkIsRestrictedToDefaultNonTestRoot() throws {
        let root = URL(fileURLWithPath: "/tmp/cch-link-test-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("run-link")
        try fm.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("untouched"))
        let before = try fm.destinationOfSymbolicLink(atPath: link.path)
        let store = AccountStore(paths: CCHPaths(root: root.appendingPathComponent("instance"))) {
            XCTFail("XCTest must skip even looking up the link")
            return link
        }
        try store.prepareDirectories()
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), before)
    }

    func testClaudeDownloadRequiresCurrentBaseInWorkspace() throws {
        let config = fixtureAccount()
        let (workspace, root) = try makeModel(outdatedBase: true, account: config)
        defer { dispose(workspace, root) }
        let account = try XCTUnwrap(workspace.selected)
        workspace.openRuntimeMenuAction(for: account)
        XCTAssertEqual(workspace.runtimeMenuTitle, "更新运行环境")
        XCTAssertEqual(workspace.sheet?.id, AppModel.Sheet.baseSetup.id)
        XCTAssertNil(workspace.dialog)
        let live = BaseSetupView.liveFacts(workspace)
        XCTAssertEqual(SetupScreenSpec.derive(live.snapshot(.sheet, runtimeRequested: true)).title, "需要更新运行环境")
        XCTAssertThrowsError(try ReleaseBaseSmoke.requireOutdatedSource(AccountStore(paths: CCHPaths(root: root)))) {
            // The UI's tiny fixture carries capability metadata but has no disk identity.
            XCTAssertTrue(String(describing: $0).contains("outdated source"))
        }
        workspace.deferClaudeCode()
        workspace.downloadClaudeCode()
        XCTAssertTrue(workspace.claudeSetupDeferred)
        XCTAssertEqual(workspace.claudeCache.state, .idle)
    }

    func testNoAccountCreationWhilePreparing() throws {
        XCTAssertTrue(AppModel.canCreateAccount(baseNeedsSetup: false, baseWorking: false, claudeWorking: false))
        XCTAssertFalse(AppModel.canCreateAccount(baseNeedsSetup: false, baseWorking: true, claudeWorking: false), "runtime downloading")
        XCTAssertFalse(AppModel.canCreateAccount(baseNeedsSetup: false, baseWorking: false, claudeWorking: true), "Claude Code downloading")
        XCTAssertFalse(AppModel.canCreateAccount(baseNeedsSetup: true, baseWorking: false, claudeWorking: false))
        for facts in [freshDownloading, outdated, claudeDownloading] {
            XCTAssertFalse(spec(facts).newAccountEnabled)
        }
    }

    func testNewAccountUsesTheLiveSetupGate() throws {
        let (outdated, oldRoot) = try makeModel(outdatedBase: true)
        defer { dispose(outdated, oldRoot) }
        outdated.newAccount()
        XCTAssertEqual(outdated.sheet?.id, AppModel.Sheet.baseSetup.id)
        let (ready, readyRoot) = try makeModel(readyBase: true)
        defer { dispose(ready, readyRoot) }
        ready.newAccount()
        guard case .newAccount? = ready.sheet else { return XCTFail("Ready runtime must open the account wizard") }
    }

    /// No footnotes, intros or step bars on either surface: nothing can tell the page to 「关闭此窗口」.
    func testBaseDownloadIncludesSpeed() throws {
        var transfer = DownloadProgress(received: 100_000_000, at: 1)
        XCTAssertNil(transfer.sample(received: 101_000_000, complete: false, at: 1.1))
        let speed = try XCTUnwrap(transfer.sample(received: 103_000_000, complete: false, at: 1.5))
        XCTAssertEqual(DownloadProgress.detail(received: 103_000_000, total: 200_000_000, bytesPerSecond: speed),
                       "103 / 200 MB · 6.0 MB/s")
        XCTAssertEqual(DownloadProgress.detail(received: 103_000_000, total: nil, bytesPerSecond: speed),
                       "103 / — MB · 6.0 MB/s")
    }

    func testSourceLintSetupScreenSaysNoMoreThanTitleProgressAndButtons() throws {
        let src = try source("UI/BaseSetupView.swift")
        for gone in ["关闭此窗口", "断点继续", "不会改动现有数据", "SetupSteps", "NoteBox", "spec.intro", "footnote",
                     "高级选项", "恢复官方地址", "导入本地运行环境", "开始下载", "稍后在偏好设置中下载",
                     "SHA-256（可选）", "恢复默认", "NodeField("] {
            XCTAssertFalse(src.contains(gone), gone)
        }
        for kept in ["其他来源", "重新下载", "从文件导入…"] {
            XCTAssertTrue(src.contains(kept), kept)
        }
    }

    /// 新建账号: no preview box, no cch line, no mode notes, no footer slogans, no timer; two warnings only.
    func testSourceLintNodeSheetKeepsOnlyTheTwoWarnings() throws {
        let src = try source("UI/NodeSheet.swift")
        let sheet = try XCTUnwrap(src.components(separatedBy: "struct NodeSheet: View").last?
            .components(separatedBy: "struct WizardProgressBar").first)
        for gone in ["exitPreview", "终端命令：", "之后可随时绑定固定节点", "零直连：断网时", "检测通过", "%02d:%02d",
                     "高级选项", "下一步：", "ClaudeLoginGuide", "修改节点", "重新解析"] {
            XCTAssertFalse(sheet.contains(gone), gone)
        }
        XCTAssertTrue(sheet.contains("wizard.spec.warning"), "升级 / 更换 warnings come from NodeSheetSpec")
        XCTAssertEqual(NodeCheckStep.allCases.map(\.title), ["连通", "出口 IP", "DNS"])
    }

    /// 「＋ 添加」 opens the folder chooser itself: no sheet, a generated alias, the sensitive-folder alert kept.
    func testSourceLintAddFolderGoesStraightToTheChooser() throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/UI/FolderSheet.swift").standardizedFileURL.path))
        let model = try source("AppModel.swift")
        let pick = try XCTUnwrap(model.range(of: "func pickFolder(").map { String(model[$0.lowerBound...].prefix(500)) })
        XCTAssertTrue(pick.contains("chooseFolder("), pick)
        XCTAssertTrue(pick.contains("FolderPolicy.shareName("), pick)
        XCTAssertTrue(pick.contains("confirmFolder("), "sensitive locations still stop at the alert")
        XCTAssertTrue(model.contains("panel.message =") && model.contains("Self.folderChooserAccessMessage"))
        XCTAssertEqual(AppModel.folderChooserAccessMessage, "账号环境可读写所选文件夹。")
        XCTAssertFalse(model.contains("case addFolder("))
        let confirm = try XCTUnwrap(model.range(of: "func confirmFolder(").map { String(model[$0.lowerBound...].prefix(700)) })
        XCTAssertTrue(confirm.contains(".folderWarning("), confirm)
        XCTAssertEqual(FolderPolicy.shareName(for: "/Users/x/proj", existing: ["proj"]), "proj-2", "aliases never clash")
    }

    /// Alerts: one consequence each; the data-loss and safety sentences stay.
    func testAlertsKeepOnlyTheConsequence() {
        XCTAssertTrue(DialogsModifier.resetMessage.contains("清空客机内所有文件"))
        XCTAssertTrue(DialogsModifier.upgradeMessage.contains("清除未迁移文件与浏览器登录态"))
        XCTAssertTrue(DialogsModifier.deleteMessage.contains("不可恢复"))
        XCTAssertTrue(FolderPolicy.Warning.homeDirectory.message.contains("家目录"))
        XCTAssertTrue(FolderPolicy.Warning.sensitive("~/.ssh").message.contains("密钥"))
        for m in [DialogsModifier.shutdownMessage, DialogsModifier.resetMessage, DialogsModifier.upgradeMessage, DialogsModifier.deleteMessage] {
            XCTAssertLessThanOrEqual(m.count, 24, m)
        }
    }

    /// The workspace shows at most one banner: 启动未确认 > 断开 > 错误 > 登录中.
    func testOneBannerAtATime() {
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: true, error: "x", oauthPending: true,
                                           startupError: "启动未确认"), .startupError("启动未确认"))
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: true, error: "x", oauthPending: true), .disconnect)
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: false, error: "x", oauthPending: true), .error("x"))
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: false, error: nil, oauthPending: true), .oauth)
        XCTAssertNil(WorkspaceBanner.pick(disconnected: false, error: nil, oauthPending: false))
    }

    // MARK: offscreen layout

    /// 新建账号: every tab, 两跳 off and on, fits under the sheet limit; 两跳 adds the 前置节点 field.
    func testNodeSheetFitsEveryTab() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        var heights: [NetworkMode: CGFloat] = [:]
        for mode in [NetworkMode.fixedNode, .hostDirect, .offline] {
            let size = fitting(nodeSheet(model, mode), model: model)
            XCTAssertEqual(size.width, 456, accuracy: 0.5, "\(mode)")
            XCTAssertGreaterThan(size.height, 200, "\(mode): title, body and footer all laid out")
            XCTAssertLessThanOrEqual(size.height, Self.sheetLimit, "\(mode): \(size.height)pt is cut off")
            heights[mode] = size.height
        }
        let folded = try XCTUnwrap(heights[.fixedNode])
        let unfolded = fitting(nodeSheet(model, .fixedNode, twoHop: true), model: model).height
        XCTAssertGreaterThan(unfolded, folded, "两跳 adds the 前置节点 field")
        XCTAssertLessThanOrEqual(unfolded, Self.sheetLimit, "两跳: \(unfolded)pt is cut off")
        // Short tabs shrink: no blank space left over from the fixed-node form.
        XCTAssertLessThan(try XCTUnwrap(heights[.hostDirect]), folded)
        XCTAssertLessThan(try XCTUnwrap(heights[.offline]), folded)
    }

    /// 正在准备 cchouse / 需要更新运行环境: the card fits the main area at the window's minimum size.
    func testSetupPageFitsTheMainArea() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        for (name, facts) in [("fresh", freshDownloading), ("paused", freshPaused), ("outdated", outdated), ("claude", claudeDownloading)] {
            let size = fitting(setupView(model, facts), model: model)
            XCTAssertGreaterThan(size.height, 160, "\(name): icon, title and progress / form")
            XCTAssertLessThanOrEqual(size.height, Self.pageCanvas.height, "\(name): \(size.height)pt")
            XCTAssertLessThanOrEqual(size.width, Self.pageCanvas.width, "\(name): \(size.width)pt")
        }
        let sheet = fitting(setupView(model, claudeDownloading, inSheet: true), model: model)
        XCTAssertEqual(sheet.width, 460, accuracy: 0.5)
        XCTAssertLessThanOrEqual(sheet.height, Self.sheetLimit)
    }

    // MARK: snapshots (CCH_UPDATE_SHOTS=1)

    func testRenderPreferencesUpdateRateLimited() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        try shot("preferences-update-rate-limited",
                 PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache,
                                  previewUpdate: .rateLimited(UpdateChecker.releasesPageURL, retryAfterSeconds: 60)),
                 model: model)
    }

    func testRenderAccountMenuCopyCommand() throws {
        var config = fixtureAccount()
        config.id = AccountID("claude")!
        config.displayName = "Claude"
        let (model, root) = try makeModel(readyBase: true, account: config)
        defer { dispose(model, root) }
        let account = try XCTUnwrap(model.selected)
        try shot("account-menu-copy-command", MoreMenu(rt: account, previewOpen: true, previewCLIInstalled: true),
                 model: model)
    }

    func testRenderWorkspaceStartupUnconfirmed() throws {
        let (model, root) = try makeModel(account: fixtureAccount())
        defer { dispose(model, root) }
        let runtime = try XCTUnwrap(model.selected)
        defer { runtime.teardown(error: nil) }
        let instance = runtime.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        var deadline: (@MainActor () -> Void)?
        runtime.didStartMachine(for: instance, scheduleDeadline: { deadline = $0 }, connectGuest: {})
        try XCTUnwrap(deadline)()
        XCTAssertEqual(runtime.workspaceSidebarStatus, "启动未确认")
        XCTAssertEqual(runtime.workspaceToolbarStatus, "启动未确认")
        XCTAssertEqual(runtime.workspaceStatusDot, Palette.grayDot)
        XCTAssertFalse(runtime.workspaceStatusHalo)
        XCTAssertNil(runtime.workspaceBootOverlay(for: .browser))
        try shot("workspace-startup-unconfirmed", RootView(), model: model, canvas: CGSize(width: 940, height: 600))
    }

    func testRenderShots() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        if updatingShots { try FileManager.default.createDirectory(at: Self.shotsDir, withIntermediateDirectories: true) }

        try shot("setup-page-fresh", setupView(model, freshDownloading), model: model, canvas: Self.pageCanvas)
        try shot("setup-page-paused", setupView(model, freshPaused), model: model, canvas: Self.pageCanvas)
        try shot("setup-sheet-paused", setupView(model, freshPaused, inSheet: true), model: model)
        // 「其他来源」 with a resume point of the official archive: 重新下载 and the official file import, no link field.
        let runDir = model.store.paths.runDir
        try BaseResume(url: OfficialBaseFixture.url, expectedSHA256: OfficialBaseFixture.sha256, resumeData: Data("resume".utf8),
                       receivedBytes: 200 << 20).save(runDir: runDir)
        XCTAssertNotNil(model.baseSetup.resumable)
        try shot("setup-sheet-other-sources", setupView(model, freshPaused, inSheet: true, otherSourcesOpen: true), model: model)
        BaseResume.clear(runDir: runDir)
        try shot("setup-page-outdated", setupView(model, outdated), model: model, canvas: Self.pageCanvas)
        try shot("setup-page-claude", setupView(model, claudeDownloading), model: model, canvas: Self.pageCanvas)
        try shot("setup-sheet-claude", setupView(model, claudeDownloading, inSheet: true), model: model)
        var failedUpdate = BaseSetupView.Facts(baseAvailable: true, baseOutdated: false, baseUpdateAvailable: true)
        failedUpdate.base = .failed("运行环境下载失败", detail: nil)
        try shot("setup-sheet-base-failed", setupView(model, failedUpdate, inSheet: true, runtimeRequested: true), model: model)
        let (ready, readyRoot) = try makeModel(readyBase: true)
        defer { dispose(ready, readyRoot) }
        XCTAssertTrue(ready.canCreateAccount, "fixture: 新建账号 shows its enabled state")
        try shot("node-fixed-default", nodeSheet(ready, .fixedNode), model: ready)
        try shot("node-fixed-advanced", nodeSheet(ready, .fixedNode, twoHop: true), model: ready)
        try shot("node-hostdirect", nodeSheet(ready, .hostDirect), model: ready)
        try shot("node-offline", nodeSheet(ready, .offline), model: ready)
        for (name, mode) in [("node-bind-hostdirect", NetworkMode.hostDirect), ("node-bind-offline", .offline)] {
            let config = fixtureAccount(mode)
            let account = AccountRuntime(config: config, store: AccountStore(paths: CCHPaths(root: readyRoot)))
            let wizard = NodeWizard(model: ready, kind: .replace(account), prefill: nil)
            let sheet = NodeSheet(wizard: wizard)
            XCTAssertLessThanOrEqual(fitting(sheet, model: ready).height, Self.sheetLimit)
            try shot(name, sheet, model: ready)
            let confirmation = NodeWizard(model: ready, kind: .replace(account), prefill: nil)
            confirmation.phase = .passed
            try shot(name + "-confirm", NodeSheet(wizard: confirmation), model: ready)
        }

        let config = fixtureAccount()
        let (workspace, workspaceRoot) = try makeModel(outdatedBase: true, account: config)
        defer { dispose(workspace, workspaceRoot) }
        let account = try XCTUnwrap(workspace.selected)
        try shot("overview-outdated", OverviewView(rt: account), model: workspace, canvas: Self.pageCanvas)
        try shot("preferences-outdated", PreferencesSheet(setup: workspace.baseSetup, claudeCache: workspace.claudeCache),
                 model: workspace)
        XCTAssertFalse(workspace.canCreateAccount)
        try shot("node-binding-transition", NodeCard(rt: account, previewBinding: true), model: workspace, canvas: CGSize(width: 440, height: 110))
        let busy = account
        let busyPermit = try XCTUnwrap(busy.beginOperation(.restart))
        try shot("account-menu-restarting", MoreMenu(rt: busy, previewOpen: true), model: ready)
        busy.finishOperation(busyPermit)
        try shot("account-menu-outdated", MoreMenu(rt: account, previewOpen: true), model: workspace)
        try shot("welcome-disabled", WelcomeView(), model: workspace, canvas: Self.pageCanvas)
    }

    func testRenderWorkspaceUpgradeLocked() throws {
        let (upgradeModel, upgradeRoot) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(upgradeModel, upgradeRoot) }
        let upgrading = try XCTUnwrap(upgradeModel.selected)
        let permit = try XCTUnwrap(upgrading.beginOperation(.upgrade))
        upgrading.upgrading = .backingUp
        defer { upgrading.upgrading = nil; upgrading.finishOperation(permit) }
        upgradeModel.setTab(.browser)
        XCTAssertEqual(upgradeModel.tab, .overview)
        try shot("workspace-upgrade-locked", WorkspaceView(rt: upgrading), model: upgradeModel,
                 canvas: Self.pageCanvas, comparePixels: true)
    }

    /// Renders at the display's backing scale in the light (aqua) appearance.
    private func shot<V: View>(_ name: String, _ view: V, model: AppModel, canvas: CGSize? = nil,
                               comparePixels: Bool = false) throws {
        let host = host(view, model: model)
        let size = canvas ?? host.fittingSize
        // Use an offscreen window so the system draws layers and text fields at its native backing scale.
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        // Let SwiftUI settle (onAppear, disclosure state) before drawing.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()

        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        XCTAssertGreaterThanOrEqual(rep.pixelsWide, Int(size.width), name)
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance {
            host.cacheDisplay(in: host.bounds, to: rep)
        }
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let path = Self.shotsDir.appendingPathComponent("\(name).png")
        let rendererPath = path.deletingPathExtension().appendingPathExtension("renderer.txt")
        let renderer = comparePixels ? try rendererID(scale: window.backingScaleFactor) : nil
        if updatingShots {
            try png.write(to: path, options: .atomic)
            if let renderer {
                try (renderer + "\n").write(to: rendererPath, atomically: true, encoding: .utf8)
            }
        } else if let renderer {
            let hostedPath = Self.shotsDir.appendingPathComponent("hosted", isDirectory: true)
                .appendingPathComponent(path.lastPathComponent)
            let baselines = try [path, hostedPath].map { candidate in
                let record = candidate.deletingPathExtension().appendingPathExtension("renderer.txt")
                let identifier = try String(contentsOf: record, encoding: .utf8).trimmingCharacters(in: .newlines)
                return (path: candidate, renderer: identifier)
            }
            let matching = baselines.first { $0.renderer == renderer }
            let hostedCI = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"
            // Runner updates can change the build number without changing the rendered pixels.
            // CI still runs the exact comparison against its baseline when the identifier changes.
            guard let baseline = matching ?? (hostedCI ? baselines.last : nil) else {
                let available = baselines.map { $0.renderer }.joined(separator: ", ")
                throw XCTSkip("\(name): no pixel baseline for \(renderer). Available: \(available).")
            }
            if baseline.renderer != renderer {
                print("\(name): renderer changed from \(baseline.renderer) to \(renderer), comparing hosted baseline exactly")
            }
            let saved = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: baseline.path)), name)
            print("\(name): comparing \(baseline.path.deletingLastPathComponent().lastPathComponent)/\(path.lastPathComponent) on \(renderer)")
            try compareShot(name, baseline: saved, renderedPNG: png)
        } else {
            let saved = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: path)), name)
            XCTAssertGreaterThan(saved.pixelsWide, 0, name)
            XCTAssertGreaterThan(saved.pixelsHigh, 0, name)
        }
    }

    private func rendererID(scale: CGFloat) throws -> String {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var version = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &version, &size, nil, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let build = String(decoding: version.prefix(while: { $0 != 0 }), as: UTF8.self)
        return "macOS build \(build), \(scale)x"
    }

    private func compareShot(_ name: String, baseline: NSBitmapImageRep, renderedPNG: Data) throws {
        let actual = try XCTUnwrap(NSBitmapImageRep(data: renderedPNG), name)
        let width = actual.pixelsWide, height = actual.pixelsHigh
        let sameSize = baseline.pixelsWide == width && baseline.pixelsHigh == height
        var differences = 0
        var diff: NSBitmapImageRep?
        if sameSize {
            let expected = try rgba(baseline), rendered = try rgba(actual)
            if expected == rendered {
                print("\(name): 0 of \(width * height) pixels differ")
                return
            }
            let mask = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 4,
                                                      bitsPerPixel: 32))
            let bytes = try XCTUnwrap(mask.bitmapData)
            for pixel in stride(from: 0, to: expected.count, by: 4) {
                let changed = expected[pixel..<pixel + 4] != rendered[pixel..<pixel + 4]
                bytes[pixel] = changed ? 255 : 0
                bytes[pixel + 1] = 0
                bytes[pixel + 2] = 0
                bytes[pixel + 3] = 255
                if changed { differences += 1 }
            }
            diff = mask
        }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("cchux-shot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try renderedPNG.write(to: output.appendingPathComponent("actual.png"), options: .atomic)
        if let diff {
            let png = try XCTUnwrap(diff.representation(using: .png, properties: [:]))
            try png.write(to: output.appendingPathComponent("diff.png"), options: .atomic)
        }
        let reason = sameSize ? "\(differences) of \(width * height) pixels differ"
            : "expected \(baseline.pixelsWide)×\(baseline.pixelsHigh), rendered \(width)×\(height)"
        XCTFail("\(name): \(reason). Rendered evidence: \(output.path)")
    }

    private func rgba(_ bitmap: NSBitmapImageRep) throws -> Data {
        let image = try XCTUnwrap(bitmap.cgImage)
        let bytesPerRow = image.width * 4
        let color = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                                              bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: color,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(context.data), count: bytesPerRow * image.height)
    }
}

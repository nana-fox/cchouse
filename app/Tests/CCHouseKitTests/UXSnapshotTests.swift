import AppKit
import CCHCore
import CryptoKit
import SwiftUI
import Vision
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

    /// Short root under /tmp so control.sock fits a unix socket path.
    private func makeModel(readyBase: Bool = false, account: AccountConfig? = nil, runtimeUpdate: Bool = false, pausedDownload: Bool = false, state: GlobalState? = nil) throws -> (AppModel, URL) {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cchux-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        if pausedDownload {
            try FileOps.writeAtomically(Data("paused\n".utf8), to: paths.runDir.appendingPathComponent("base-paused"), mode: 0o600)
            try FileManager.default.createDirectory(at: paths.downloadsPartDir, withIntermediateDirectories: true)
            let partial = paths.downloadsPartDir.appendingPathComponent(String(repeating: "a", count: 64) + ".part")
            try Data("partial".utf8).write(to: partial)
        }
        if let account { try store.save(account) }
        if let state { store.saveState(state) }
        else {
            var state = GlobalState()
            state.interfaceLanguage = "zh" // Stable fixture language regardless of the test host.
            store.saveState(state)
        }
        if readyBase {
            let media = Data("fixture".utf8)
            let hash = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
            try media.write(to: paths.baseDisk)
            try media.write(to: paths.baseEFI)
            try BaseManifest(version: "13.20261204.1", diskID: hash, diskSHA256: hash,
                             diskSize: UInt64(media.count), efiSHA256: hash).encoded().write(to: paths.baseManifest)
            let version = "2.1.1"
            let directory = paths.claudeVersionsDir.appendingPathComponent(version)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileOps.writeAtomically(media, to: directory.appendingPathComponent("claude"), mode: 0o700)
            try Data((version + "\n").utf8).write(to: paths.claudeCurrentFile)
        }
        let bundle: Bundle
        if runtimeUpdate {
            let bundleURL = root.appendingPathComponent("Runtime.bundle")
            let contents = bundleURL.appendingPathComponent("Contents")
            let resources = contents.appendingPathComponent("Resources")
            let repoResources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources")
            try FileManager.default.createDirectory(at: resources.appendingPathComponent("guest"), withIntermediateDirectories: true)
            let info: [String: Any] = ["CFBundleIdentifier": "com.cchouse.snapshot", "CFBundlePackageType": "BNDL",
                                       "CCHGuestBinChecksums": ["cch-guestd": String(repeating: "a", count: 64)]]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            for name in ["runtime-manifest.json", "Packages.gz"] {
                try FileManager.default.copyItem(at: repoResources.appendingPathComponent(name),
                                                 to: resources.appendingPathComponent(name))
            }
            bundle = try XCTUnwrap(Bundle(url: bundleURL))
        } else { bundle = .main }
        let languageRoot = root.appendingPathComponent("Interface.bundle/Contents")
        let languageResources = languageRoot.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: languageResources, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.cchouse.ux-languages",
            "CFBundlePackageType": "BNDL", "CFBundleDevelopmentRegion": "zh-Hans", "CFBundleLocalizations": ["zh-Hans", "en"]],
            format: .xml, options: 0).write(to: languageRoot.appendingPathComponent("Info.plist"))
        let repoResources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources")
        for language in ["en.lproj", "zh-Hans.lproj"] {
            try FileManager.default.copyItem(at: repoResources.appendingPathComponent(language), to: languageResources.appendingPathComponent(language))
        }
        let interfaceBundle = try XCTUnwrap(Bundle(url: languageRoot.deletingLastPathComponent()))
        let model = try AppModel(paths: paths, secrets: nil, runtimeBundle: bundle, interfaceBundle: interfaceBundle)
        if runtimeUpdate { XCTAssertTrue(model.baseUpdateAvailable) }
        if readyBase { XCTAssertTrue(model.canCreateAccount) }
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
        settle(host)
        return host
    }

    /// CCSheet measures its parts on the first pass and sizes itself on the next.
    private func settle(_ view: NSView, seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        view.layoutSubtreeIfNeeded()
    }

    private func fitting<V: View>(_ view: V, model: AppModel) -> CGSize { host(view, model: model).fittingSize }

    /// 新建账号 on the given network mode inside the account-entry sheet.
    private func nodeSheet(_ model: AppModel, _ mode: NetworkMode, relayExpanded: Bool = false) -> AccountEntrySheet {
        let w = NodeWizard(model: model, kind: .new, prefill: nil)
        w.netMode = mode
        w.relayExpanded = relayExpanded
        return AccountEntrySheet(wizard: w, restoreFlow: RestoreFlow(model: model))
    }

    // Source lint checks frozen presentation wiring separately from behavioral tests.
    private func source(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/\(path)").standardizedFileURL, encoding: .utf8)
    }

    private func setupView(_ model: AppModel, _ facts: BaseSetupView.Facts, inSheet: Bool = false) -> BaseSetupView {
        BaseSetupView(setup: model.baseSetup, inSheet: inSheet, preview: facts)
    }

    private let freshDownloading = BaseSetupView.Facts(
        state: .working(title: "正在下载运行环境…", detail: "211 / 718 MB · 12.4 MB/s", fraction: 0.294))
    private let freshInstalling = BaseSetupView.Facts(
        state: .working(title: "正在安装运行环境…", detail: nil, fraction: 0.6))
    private let freshPaused = BaseSetupView.Facts(downloadPaused: true, hasPartial: true)
    private let failedUpdate = BaseSetupView.Facts(updating: true,
        state: .failed("下载未完成，请稍后重试。已下载的部分已保留。", detail: "snapshot.debian.org（HTTP 503）"))

    func testBindingConfirmationReflectsSourceAndStoppedVM() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        let store = AccountStore(paths: CCHPaths(root: root))
        let offline = NodeWizard(model: model, kind: .replace(AccountRuntime(config: fixtureAccount(.offline), store: store)), prefill: nil)
        XCTAssertTrue(offline.spec.warning?.contains("离线") == true)
        offline.phase = .passed
        XCTAssertTrue(offline.spec.warning?.contains("只通过代理上网") == true)
        let host = NodeWizard(model: model, kind: .replace(AccountRuntime(config: fixtureAccount(.hostDirect), store: store)), prefill: nil)
        host.phase = .passed
        XCTAssertTrue(host.spec.warning?.contains("只通过代理上网") == true)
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



    func testNoAccountCreationWhilePreparing() {
        XCTAssertFalse(AppModel.canCreateAccount(baseNeedsSetup: true))
        XCTAssertFalse(AppModel.canCreateAccount(baseNeedsSetup: false, baseWorking: true))
        XCTAssertFalse(AppModel.canCreateAccount(baseNeedsSetup: false, claudeWorking: true))
        XCTAssertTrue(AppModel.canCreateAccount(baseNeedsSetup: false))
    }

    func testNewAccountUsesTheLiveSetupGate() throws {
        let (fresh, freshRoot) = try makeModel()
        defer { dispose(fresh, freshRoot) }
        fresh.newAccount()
        XCTAssertNil(fresh.sheet)
        let (ready, readyRoot) = try makeModel(readyBase: true)
        defer { dispose(ready, readyRoot) }
        ready.newAccount()
        guard case .accountEntry(.new, _)? = ready.sheet else { return XCTFail("Ready runtime must open the account wizard") }
        let entryID = ready.sheet?.id
        ready.sheet = nil
        ready.restoreBackup()
        guard case .accountEntry(.restore, _)? = ready.sheet else { return XCTFail("Ready runtime must open the restore wizard") }
        XCTAssertEqual(ready.sheet?.id, entryID)
        fresh.restoreBackup()
        XCTAssertNil(fresh.sheet, "Restore waits for runtime preparation, just like new account creation")

        // ⇧⌘R with 新建账号 already open asks the sheet to switch in place instead of doing nothing.
        ready.sheet = nil
        ready.newAccount()
        let before = ready.accountEntryRestoreRequest
        ready.restoreBackup()
        guard case .accountEntry(.new, _)? = ready.sheet else { return XCTFail("The open sheet keeps its drafts") }
        XCTAssertEqual(ready.accountEntryRestoreRequest, before + 1)
        ready.newAccount()
        XCTAssertEqual(ready.accountEntryRestoreRequest, before + 1, "⌘N on an open sheet asks for nothing")
        XCTAssertEqual(fresh.newAccountHelp, "运行环境未就绪，完成准备后可新建")
        XCTAssertEqual(ready.newAccountHelp, "新建账号（⌘N）")
    }

    func testRestoreShortcutSwitchesTheOpenNewAccountPage() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        let restorePage = fitting(AccountEntrySheet(wizard: NodeWizard(model: model, kind: .new, prefill: nil),
                                                    restoreFlow: RestoreFlow(model: model), mode: .restore), model: model).height
        model.newAccount()
        // Any later page (here: 检测中) keeps its place; only the 新建 edit page switches.
        let checking = NodeWizard(model: model, kind: .new, prefill: nil)
        checking.phase = .checking
        let busy = host(AccountEntrySheet(wizard: checking, restoreFlow: RestoreFlow(model: model)), model: model)
        let edit = host(AccountEntrySheet(wizard: NodeWizard(model: model, kind: .new, prefill: nil),
                                          restoreFlow: RestoreFlow(model: model)), model: model)
        let busyHeight = busy.fittingSize.height
        XCTAssertGreaterThan(abs(edit.fittingSize.height - restorePage), 20, "fixture: the two pages differ in height")
        model.restoreBackup()
        settle(edit, seconds: 0.4)
        settle(busy)
        XCTAssertEqual(edit.fittingSize.height, restorePage, accuracy: 1, "⇧⌘R switches the open 新建 page to 恢复")
        XCTAssertEqual(busy.fittingSize.height, busyHeight, accuracy: 1, "检测中 ignores the request")
    }

    func testTabShortcutsAndPowerGate() {
        XCTAssertEqual(AppModel.Tab.allCases.map(\.shortcutLabel), ["⌘1", "⌘2", "⌘3"])
        XCTAssertTrue(AppModel.canSelectTab(.overview, hasAccount: true, lifecycleRefusal: "正在重置账号环境", sheetOpen: false))
        XCTAssertFalse(AppModel.canSelectTab(.browser, hasAccount: true, lifecycleRefusal: "正在重置账号环境", sheetOpen: false))
        XCTAssertFalse(AppModel.canSelectTab(.terminal, hasAccount: false, lifecycleRefusal: nil, sheetOpen: false))
        XCTAssertFalse(AppModel.canSelectTab(.overview, hasAccount: true, lifecycleRefusal: nil, sheetOpen: true))
        XCTAssertTrue(AppModel.canSelectTab(.terminal, hasAccount: true, lifecycleRefusal: nil, sheetOpen: false))
        // 视图 menu checkmark and the segmented control follow the tab on screen, not the remembered one.
        XCTAssertEqual(AppModel.visibleTab(.terminal, lifecycleRefusal: "正在重置账号环境"), .overview)
        XCTAssertEqual(AppModel.visibleTab(.terminal, lifecycleRefusal: nil), .terminal)
        XCTAssertNil(PowerControlSpec.disabledReason(vmState: .running, lifecycleRefusal: nil))
        XCTAssertEqual(PowerControlSpec.disabledReason(vmState: .stopping, lifecycleRefusal: nil), "正在关机…")
        XCTAssertEqual(PowerControlSpec.disabledReason(vmState: .stopped, lifecycleRefusal: "cchouse 正在退出"), "cchouse 正在退出")
        XCTAssertEqual(PowerControlSpec.title(.stopped), "启动")
        XCTAssertEqual(PowerControlSpec.title(.starting), "关机")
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
        for removed in ["其他来源", "从文件导入…", "需要更新运行环境"] {
            XCTAssertFalse(src.contains(removed), removed)
        }
        XCTAssertTrue(src.contains("清除未完成的下载"))
    }

    /// 新建账号 uses only the feedback specified by the wizard.
    func testSourceLintNodeSheetUsesSpecWarnings() throws {
        let src = try source("UI/NodeSheet.swift")
        let sheet = try XCTUnwrap(src.components(separatedBy: "struct NodeSheet: View").last?
            .components(separatedBy: "struct WizardProgressBar").first)
        for gone in ["exitPreview", "终端命令：", "之后可随时绑定固定节点", "零直连：断网时", "检测通过", "%02d:%02d",
                     "高级选项", "下一步：", "ClaudeLoginGuide", "修改节点", "重新解析"] {
            XCTAssertFalse(sheet.contains(gone), gone)
        }
        XCTAssertTrue(sheet.contains("wizard.spec.warning"), "升级 / 更换 warnings come from NodeSheetSpec")
        XCTAssertTrue(sheet.contains("wizard.spec.latencyNote"), "the passed-state latency warning comes from NodeSheetSpec")
        XCTAssertEqual(NodeCheckStep.allCases.map(\.title), ["连接代理", "IP 固定", "域名解析"])
    }

    func testSourceLintGetNodeLinkRestraint() throws {
        let nodeSheet = try source("UI/NodeSheet.swift")
        XCTAssertTrue(nodeSheet.contains("wizard.spec.getNodeLinkTitle"))
        XCTAssertTrue(nodeSheet.contains(".buttonStyle(.ccLink)"))
        XCTAssertTrue(nodeSheet.contains("NSWorkspace.shared.open(NodeSheetSpec.cloudNodesURL)"))
        for file in ["UI/RootView.swift", "UI/Tabs.swift", "UI/AccountEntrySheet.swift",
                     "UI/PreferencesSheet.swift", "UI/BackupSheets.swift", "UI/OnboardingGuide.swift"] {
            let text = try source(file)
            XCTAssertFalse(text.contains("获取独享代理"), "\(file) must not surface cloud entry")
            XCTAssertFalse(text.contains("获取独享节点"), "\(file) must not surface cloud entry")
            XCTAssertFalse(text.contains("cloudNodesURL"), "\(file) must not reference cloudNodesURL")
        }
    }

    func testNodeWizardGetNodeLinkReactsToExitTextAndMode() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }

        let newWizard = NodeWizard(model: model, kind: .new, prefill: nil)
        XCTAssertEqual(newWizard.netMode, .fixedNode)
        XCTAssertEqual(newWizard.spec.getNodeLinkTitle, "获取独享代理")
        newWizard.exit = "  \t\n "
        XCTAssertEqual(newWizard.spec.getNodeLinkTitle, "获取独享代理")
        newWizard.exit = "socks5://192.0.2.10:1080"
        XCTAssertNil(newWizard.spec.getNodeLinkTitle)
        newWizard.exit = ""
        XCTAssertEqual(newWizard.spec.getNodeLinkTitle, "获取独享代理")
        for mode in [NetworkMode.hostDirect, .offline] {
            newWizard.netMode = mode
            XCTAssertNil(newWizard.spec.getNodeLinkTitle)
        }
        newWizard.netMode = .fixedNode
        XCTAssertEqual(newWizard.spec.getNodeLinkTitle, "获取独享代理")

        let prefilled = NodeWizard(model: model, kind: .new, prefill: "socks5://192.0.2.10:1080")
        XCTAssertNil(prefilled.spec.getNodeLinkTitle)

        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        var pending = fixtureAccount(.fixedNode)
        pending.proxy = .pendingBinding(for: pending.id)
        for account in [fixed, pending, fixtureAccount(.hostDirect), fixtureAccount(.offline)] {
            let rt = AccountRuntime(config: account, store: model.store)
            let wizard = NodeWizard(model: model, kind: .replace(rt), prefill: nil)
            XCTAssertEqual(wizard.spec.getNodeLinkTitle, "获取独享代理")
            wizard.exit = " \n "
            XCTAssertEqual(wizard.spec.getNodeLinkTitle, "获取独享代理")
            wizard.exit = "vless://uuid@example.com:443"
            XCTAssertNil(wizard.spec.getNodeLinkTitle)
            wizard.exit = ""
            for phase in [NodeWizard.Phase.checking, .passed, .failed("失败")] {
                wizard.phase = phase
                XCTAssertNil(wizard.spec.getNodeLinkTitle)
            }
        }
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
        XCTAssertTrue(DialogsModifier.resetMessage.contains("清空账号内文件与登录"))
        XCTAssertTrue(DialogsModifier.deleteMessage.contains("不可恢复"))
        XCTAssertTrue(FolderPolicy.Warning.homeDirectory.message.contains("家目录"))
        XCTAssertTrue(FolderPolicy.Warning.sensitive("~/.ssh").message.contains("密钥"))
        for m in [DialogsModifier.shutdownMessage, DialogsModifier.resetMessage, DialogsModifier.deleteMessage] {
            XCTAssertLessThanOrEqual(m.count, 24, m)
        }
    }

    /// The workspace shows at most one banner: 未响应 > 断开 > 错误 > 登录中.
    func testOneBannerAtATime() {
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: true, error: "x", oauthPending: true,
                                           startupError: "未响应"), .startupError("未响应"))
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
        let unfolded = fitting(nodeSheet(model, .fixedNode, relayExpanded: true), model: model).height
        XCTAssertGreaterThan(unfolded, folded, "relayExpanded adds the 中转代理 field")
        XCTAssertLessThanOrEqual(unfolded, Self.sheetLimit, "relayExpanded: \(unfolded)pt is cut off")
        // Short tabs shrink: no blank space left over from the fixed-node form.
        XCTAssertLessThan(try XCTUnwrap(heights[.hostDirect]), folded)
        XCTAssertLessThan(try XCTUnwrap(heights[.offline]), folded)

        // Bare IP:port:user:pass shows the amber conversion box without exceeding the sheet limit.
        let convertWizard = NodeWizard(model: model, kind: .new, prefill: "198.51.100.77:6159:user_01:pass_01")
        let convertSize = fitting(AccountEntrySheet(wizard: convertWizard, restoreFlow: RestoreFlow(model: model)), model: model)
        XCTAssertLessThanOrEqual(convertSize.height, Self.sheetLimit)
        XCTAssertFalse(convertWizard.usesRelay)
        convertWizard.front = "vless://8f2c1a2b-0000-4000-8000-000000000000@198.51.100.10:443?security=reality&pbk=K"
        XCTAssertTrue(convertWizard.usesRelay)
        XCTAssertTrue(convertWizard.relayExpanded, "setting front auto-expands the relay section")

        // Hiding the trailing link as text is typed must not resize the sheet.
        let entryWizard = NodeWizard(model: model, kind: .new, prefill: nil)
        let entryView = AccountEntrySheet(wizard: entryWizard, restoreFlow: RestoreFlow(model: model))
        let emptyHeight = fitting(entryView, model: model).height
        entryWizard.exit = "socks5://192.0.2.10:1080"
        let filledHeight = fitting(entryView, model: model).height
        XCTAssertEqual(filledHeight, emptyHeight, accuracy: 0.5)

        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        let replaceWizard = NodeWizard(model: model, kind: .replace(AccountRuntime(config: fixed, store: model.store)), prefill: nil)
        let replaceSize = fitting(NodeSheet(wizard: replaceWizard), model: model)
        XCTAssertEqual(replaceSize.width, 456, accuracy: 0.5)
        XCTAssertLessThanOrEqual(replaceSize.height, Self.sheetLimit)
    }

    /// 正在准备 cchouse / 需要更新运行环境: the card fits the main area at the window's minimum size.
    func testSetupPageFitsTheMainArea() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        for (name, facts) in [("fresh", freshDownloading), ("paused", freshPaused), ("installing", freshInstalling)] {
            let size = fitting(setupView(model, facts), model: model)
            XCTAssertGreaterThan(size.height, 160, "\(name): icon, title and progress / form")
            XCTAssertLessThanOrEqual(size.height, Self.pageCanvas.height, "\(name): \(size.height)pt")
            XCTAssertLessThanOrEqual(size.width, Self.pageCanvas.width, "\(name): \(size.width)pt")
        }
        let sheet = fitting(setupView(model, freshInstalling, inSheet: true), model: model)
        XCTAssertEqual(sheet.width, SheetLayout.standardWidth, accuracy: 0.5)
        XCTAssertLessThanOrEqual(sheet.height, Self.sheetLimit)
    }

    func testOnboardingSlidesShareUniformHeightAndFitMinWindow() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }

        // Detail area inside the 940×600 minimum window beneath the 52pt unified toolbar.
        let minDetailHeight: CGFloat = 548
        var welcomeHeights: [CGFloat] = []
        for slide in OnboardingSpec.Slide.allCases {
            model.onboardingSlide = slide
            let size = fitting(WelcomeView(), model: model)
            XCTAssertLessThanOrEqual(size.width, Self.pageCanvas.width)
            XCTAssertLessThanOrEqual(size.height, minDetailHeight, "\(slide): \(size.height)pt exceeds 940×600 detail height")
            welcomeHeights.append(size.height)
        }
        for h in welcomeHeights {
            XCTAssertEqual(h, welcomeHeights[0], accuracy: 0.5, "WelcomeView height must not jump across slides")
        }

        // Setup page in downloading / paused / installing states fits 940×600 without scrolling, and preserves onboardingSlide.
        let (freshModel, freshRoot) = try makeModel()
        defer { dispose(freshModel, freshRoot) }
        freshModel.onboardingSlide = .network
        for (name, facts) in [("fresh", freshDownloading), ("paused", freshPaused), ("installing", freshInstalling)] {
            let size = fitting(setupView(freshModel, facts), model: freshModel)
            XCTAssertLessThanOrEqual(size.height, minDetailHeight, "\(name): \(size.height)pt exceeds 940×600 detail height")
        }
        XCTAssertEqual(freshModel.onboardingSlide, .network)

        // Built-in GuideSheet is 456pt wide and fits well under the sheet limit.
        let guideSize = fitting(GuideSheet(), model: model)
        XCTAssertEqual(guideSize.width, SheetLayout.standardWidth, accuracy: 0.5)
        XCTAssertLessThanOrEqual(guideSize.height, Self.sheetLimit)
    }

    func testBackupAndRestoreSheetsFitSheetLimit() throws {
        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        let (model, root) = try makeModel(readyBase: true, account: fixed)
        defer { dispose(model, root) }
        let runtime = try XCTUnwrap(model.selected)
        let exportSize = fitting(ExportBackupSheet(rt: runtime), model: model)
        XCTAssertEqual(exportSize.width, 456, accuracy: 0.5)
        XCTAssertGreaterThan(exportSize.height, 200)
        XCTAssertLessThanOrEqual(exportSize.height, Self.sheetLimit)

        let restoreSize = fitting(AccountEntrySheet(model: model, mode: .restore, prefill: nil), model: model)
        XCTAssertEqual(restoreSize.width, 456, accuracy: 0.5)
        XCTAssertGreaterThan(restoreSize.height, 180)
        XCTAssertLessThanOrEqual(restoreSize.height, Self.sheetLimit)
    }

    func testPendingFixedNodesUseBindingWizard() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        var config = fixtureAccount(.fixedNode)
        for proxy in [nil, AccountConfig.Proxy.pendingBinding(for: config.id)] {
            config.proxy = proxy
            let runtime = AccountRuntime(config: config, store: model.store)
            let wizard = NodeWizard(model: model, kind: .replace(runtime), prefill: nil)
            XCTAssertEqual(wizard.title, "绑定代理")
            XCTAssertEqual(wizard.spec.warning, "绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。")
        }
    }

    func testRestoreFlowAppliesProbeOrCreatesPendingAccount() async throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        for passes in [true, false] {
            let inspected = BackupUXFixture.inspected(root: root, browser: false)
            try FileManager.default.createDirectory(at: inspected.stagingDir, withIntermediateDirectories: false)
            let flow = RestoreFlow(model: model, probeNode: { _, _ in
                if passes { return BackupUXFixture.probe }
                throw NodeProbeRunner.Failure(step: .connectivity, label: "代理用户名或密码错误", message: "fixture")
            })
            flow.preparePreview(inspected)
            if case .checking = flow.probeState {} else { XCTFail("Preview must start probing") }
            XCTAssertFalse(flow.canRestore(inspected))
            try await waitForRestoreState {
                if case .checking = flow.probeState { return false }
                return true
            }
            XCTAssertEqual(flow.skipBackupNode, !passes)
            flow.displayName = passes ? "Valid Node" : "Invalid Node"
            let id = try XCTUnwrap(flow.accountID)
            XCTAssertEqual(id.rawValue, passes ? "valid-node" : "invalid-node")
            flow.startRestore(inspected)
            try await waitForRestoreState {
                if case .restoring = flow.phase { return false }
                return true
            }
            guard case .ready(id, restoredBrowser: false) = flow.phase else { return XCTFail("Restore did not complete") }
            let config = try model.store.load(id)
            XCTAssertEqual(config.lastProbe, passes ? BackupUXFixture.probe : nil)
            XCTAssertEqual(config.proxy?.isPendingBinding, !passes)
            XCTAssertTrue(model.store.isFixedNodeLocked(id))
            XCTAssertEqual(flow.spec.primaryTitle, passes ? "打开" : "绑定代理")
            XCTAssertNil(flow.spec.browserNote)
            XCTAssertFalse(FileManager.default.fileExists(atPath: inspected.stagingDir.path))
        }
    }

    private func waitForRestoreState(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(predicate(), "Restore flow did not settle")
    }

    /// Every sheet uses the one 456pt shell (docs/ux/README.md §6).
    func testEverySheetIsStandardWidth() throws {
        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        let (model, root) = try makeModel(readyBase: true, account: fixed)
        defer { dispose(model, root) }
        let runtime = try XCTUnwrap(model.selected)
        XCTAssertEqual(CCSheet<EmptyView, EmptyView, EmptyView, EmptyView>.standardWidth, 456)
        let sheets: [(String, AnyView)] = [
            ("AccountEntrySheet / 新建", AnyView(nodeSheet(model, .fixedNode))),
            ("NodeSheet", AnyView(NodeSheet(wizard: NodeWizard(model: model, kind: .replace(runtime), prefill: nil)))),
            ("ExportBackupSheet", AnyView(ExportBackupSheet(rt: runtime))),
            ("AccountEntrySheet / 恢复", AnyView(AccountEntrySheet(model: model, mode: .restore, prefill: nil))),
            ("PreferencesSheet", AnyView(PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache))),
            ("BaseSetupView(inSheet:)", AnyView(setupView(model, freshPaused, inSheet: true))),
            ("GuideSheet", AnyView(GuideSheet())),
        ]
        for (name, sheet) in sheets {
            let size = fitting(sheet, model: model)
            XCTAssertEqual(size.width, 456, accuracy: 0.5, name)
            XCTAssertLessThanOrEqual(size.height, Self.sheetLimit, name)
        }
    }

    /// Switching 固定节点 → 本机网络 in an open sheet shrinks the window to the shorter content, top edge
    /// fixed: no blank band left over from the taller form.
    func testSheetShrinksInPlace() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        let wizard = NodeWizard(model: model, kind: .new, prefill: nil)
        XCTAssertEqual(wizard.netMode, .fixedNode)
        let host = host(AccountEntrySheet(wizard: wizard, restoreFlow: RestoreFlow(model: model)), model: model)
        let tall = host.fittingSize
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10_000, y: -10_000), size: tall),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        settle(host, seconds: 0.2)
        let top = window.frame.maxY
        XCTAssertEqual(window.frame.height, tall.height, accuracy: 1, "starts at the fixed-node form's height")

        wizard.netMode = .hostDirect
        settle(host, seconds: 0.3)
        settle(host, seconds: 0.2)
        let short = host.fittingSize.height
        XCTAssertLessThan(short, tall.height - 20, "本机网络 has no node fields")
        XCTAssertEqual(window.frame.height, short, accuracy: 1, "the window follows the content down")
        XCTAssertEqual(window.frame.maxY, top, accuracy: 0.5, "the top edge stays put")

        wizard.netMode = .fixedNode
        settle(host, seconds: 0.3)
        settle(host, seconds: 0.2)
        XCTAssertEqual(window.frame.height, tall.height, accuracy: 1, "and back up again")
        XCTAssertEqual(window.frame.maxY, top, accuracy: 0.5)
    }

    private func renderBitmap(_ host: NSView) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance {
            host.cacheDisplay(in: host.bounds, to: rep)
        }
        return rep
    }

    private func renderFreshBitmap<V: View>(_ view: V, model: AppModel, size: CGSize) throws -> NSBitmapImageRep {
        let h = host(view, model: model)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = h
        defer { window.contentView = nil; window.close() }
        h.frame = CGRect(origin: .zero, size: size)
        h.layoutSubtreeIfNeeded()
        settle(h, seconds: 0.25)
        return try renderBitmap(h)
    }

    /// Issue #202: updating wizard.steps / wizard.phase on a live mounted sheet must refresh all three
    /// StepRows (both on pass and on failure), matching a freshly rendered sheet instead of freezing on
    /// 「检测中… / 等待 / 等待」.
    func testNodeCheckRowsRefreshInPlace() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.offline))
        defer { dispose(model, root) }

        // 1. AccountEntrySheet (新建账号): .checking -> .passed
        do {
            let passedSteps: [NodeWizard.StepState] = [.ok("148ms"), .ok("Boston"), .ok("正常")]
            let expectedWizard = NodeWizard(model: model, kind: .new, prefill: "socks5://192.0.2.10:1080")
            expectedWizard.phase = .passed
            expectedWizard.steps = passedSteps
            let expectedHost = host(AccountEntrySheet(wizard: expectedWizard, restoreFlow: RestoreFlow(model: model)), model: model)
            let size = expectedHost.fittingSize
            let expectedRep = try renderFreshBitmap(
                AccountEntrySheet(wizard: expectedWizard, restoreFlow: RestoreFlow(model: model)),
                model: model, size: size
            )

            let wizard = NodeWizard(model: model, kind: .new, prefill: "socks5://192.0.2.10:1080")
            wizard.phase = .checking
            wizard.steps = [.running, .waiting, .waiting]
            let view = host(AccountEntrySheet(wizard: wizard, restoreFlow: RestoreFlow(model: model)), model: model)
            let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .aqua)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.contentView = nil; window.close() }
            view.frame = CGRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            settle(view, seconds: 0.2)
            _ = try renderBitmap(view)

            wizard.steps = passedSteps
            wizard.phase = .passed
            settle(view, seconds: 0.35)
            let actualPNG = try XCTUnwrap(try renderBitmap(view).representation(using: .png, properties: [:]))
            try compareShot("issue-202-account-entry-passed", baseline: expectedRep, renderedPNG: actualPNG)
        }

        // 2. NodeSheet (更换节点): .checking -> .failed, before and after the other rows pass.
        let failures: [(String, [NodeWizard.StepState], [NodeWizard.StepState], String)] = [
            ("connectivity", [.running, .waiting, .waiting], [.failed("连接代理失败"), .notRun, .notRun], "「连接代理」未通过：连接代理失败"),
            ("dns", [.ok("148ms"), .ok("Boston"), .running],
             [.ok("148ms"), .ok("Boston"), .failed("无法经代理解析域名")], "「域名解析」未通过：无法经代理解析域名"),
        ]
        for (stage, checkingSteps, failedSteps, failedMsg) in failures {
            let rt = try XCTUnwrap(model.runtimes.first)
            let expectedWizard = NodeWizard(model: model, kind: .replace(rt), prefill: "socks5://192.0.2.10:1080")
            expectedWizard.phase = .failed(failedMsg)
            expectedWizard.steps = failedSteps
            let expectedHost = host(NodeSheet(wizard: expectedWizard), model: model)
            let size = expectedHost.fittingSize
            let expectedRep = try renderFreshBitmap(NodeSheet(wizard: expectedWizard), model: model, size: size)

            let wizard = NodeWizard(model: model, kind: .replace(rt), prefill: "socks5://192.0.2.10:1080")
            wizard.phase = .checking
            wizard.steps = checkingSteps
            let view = host(NodeSheet(wizard: wizard), model: model)
            let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .aqua)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.contentView = nil; window.close() }
            view.frame = CGRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            settle(view, seconds: 0.2)
            _ = try renderBitmap(view)

            wizard.steps = failedSteps
            wizard.phase = .failed(failedMsg)
            settle(view, seconds: 0.35)
            let actualPNG = try XCTUnwrap(try renderBitmap(view).representation(using: .png, properties: [:]))
            try compareShot("node-sheet-\(stage)-failed", baseline: expectedRep, renderedPNG: actualPNG)
        }
    }

    // MARK: source lint (docs/ux/README.md §5–§6, §9)

    private func uiSources() throws -> [(name: String, text: String)] {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/UI").standardizedFileURL
        return try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }.sorted()
            .map { ($0, try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) }
    }

    /// Splits a file into its top-level `struct` bodies (name → text up to the next top-level declaration).
    private func structs(in text: String) -> [(name: String, body: String)] {
        let regex = try! NSRegularExpression(pattern: #"^(?:private |fileprivate )?struct (\w+)"#, options: .anchorsMatchLines)
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        return matches.enumerated().map { i, m in
            let end = i + 1 < matches.count ? matches[i + 1].range.location : ns.length
            return (ns.substring(with: m.range(at: 1)), ns.substring(with: NSRange(location: m.range.location, length: end - m.range.location)))
        }
    }

    /// 1. Three button levels only: no ghost / danger / amber, no bare `.plain` text buttons.
    func testSourceLintButtonHierarchy() throws {
        // Custom-chromed rows, segments and icon buttons draw their own states.
        let plainAllowed: Set = ["SidebarView", "SidebarRow", "WorkspaceTabs", "MoreMenuRow", "ToastView", "CCSegmented",
                                 "FolderRow", "TerminalDirectoryMenu", "TerminalDirRow", "SampleWorkspaceView"]
        for (name, text) in try uiSources() {
            for gone in [".ccGhost", ".ccDanger", ".ccAmber", "kind: .ghost", "kind: .danger", "kind: .amber"] {
                XCTAssertFalse(text.contains(gone), "\(name): \(gone)")
            }
            for s in structs(in: text) where s.body.contains(".buttonStyle(.plain)") {
                XCTAssertTrue(plainAllowed.contains(s.name), "\(name): \(s.name) uses .buttonStyle(.plain); use .cc or .ccLink")
            }
        }
        let theme = try source("UI/Theme.swift")
        XCTAssertTrue(theme.contains("enum Kind { case normal, primary }"))
        XCTAssertTrue(theme.contains("static var ccLink: CCLinkButtonStyle"))
    }

    /// 2. Every sheet is a CCSheet; no Spacer / fixedSize stretching or pinning its height.
    func testSourceLintSheetsUseCCSheet() throws {
        var sheets: [String] = []
        for (name, text) in try uiSources() {
            for s in structs(in: text) where s.name.hasSuffix("Sheet") && s.name != "CCSheet" && s.body.contains("View {") && s.body.contains("var body: some View") {
                sheets.append(s.name)
                XCTAssertTrue(s.body.contains("CCSheet("), "\(name): \(s.name) must use CCSheet")
                XCTAssertFalse(s.body.contains(".frame(width: 4"), "\(name): \(s.name) takes its width from CCSheet")
            }
            if name.contains("Sheet") || name == "BaseSetupView.swift" {
                XCTAssertFalse(text.contains("Spacer(minLength: 0)"), "\(name): the body is top-aligned, nothing stretches it")
                // No height pinning: `.fixedSize(vertical:)` anywhere, or `.fixedSize(` on the body's outer container
                // (a modifier at the `var body` level). Wrapping text inside rows keeps its `.fixedSize(horizontal: false, …)`.
                XCTAssertFalse(text.contains(".fixedSize(vertical:"), "\(name): .fixedSize(vertical:)")
                for line in text.components(separatedBy: "\n") where Self.pinsOuterContainer(line, file: name) {
                    XCTFail("\(name): outer container pinned by \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertEqual(Set(sheets), ["NodeSheet", "ExportBackupSheet", "AccountEntrySheet", "PreferencesSheet", "GuideSheet"])
        let setup = try source("UI/BaseSetupView.swift")
        XCTAssertTrue(setup.contains("CCSheet("), "the 运行环境 sheet shares the shell")
    }

    /// A `.fixedSize(` at the body's outer level, alone or right after the closing bracket on the same line
    /// (`        }.fixedSize(…)`). Wrapped text deeper inside rows keeps its `.fixedSize(horizontal: false, …)`.
    static func pinsOuterContainer(_ line: String, file: String) -> Bool {
        let indent = file == "BaseSetupView.swift" ? "{8,12}" : "{8}"
        return line.range(of: "^ \(indent)[)}\\]]*\\.fixedSize\\(", options: .regularExpression) != nil
    }

    func testSourceLintOuterPinDetection() {
        XCTAssertTrue(Self.pinsOuterContainer("        .fixedSize(horizontal: false, vertical: true)", file: "X.swift"))
        XCTAssertTrue(Self.pinsOuterContainer("        }.fixedSize(horizontal: false, vertical: true)", file: "X.swift"))
        XCTAssertTrue(Self.pinsOuterContainer("        ).fixedSize()", file: "X.swift"))
        XCTAssertTrue(Self.pinsOuterContainer("            }.fixedSize()", file: "BaseSetupView.swift"))
        // Multi-line text inside a row may still wrap.
        XCTAssertFalse(Self.pinsOuterContainer("                    .fixedSize(horizontal: false, vertical: true)", file: "X.swift"))
        XCTAssertFalse(Self.pinsOuterContainer("            Text(x).fixedSize(horizontal: false, vertical: true)", file: "X.swift"))
        XCTAssertFalse(Self.pinsOuterContainer("            }.fixedSize()", file: "X.swift"))
    }

    /// 3. Esc always answers: the × holds `.cancelAction` unless the footer's own 取消 does.
    func testSourceLintSheetsAnswerEscape() throws {
        let chrome = try source("UI/SheetChrome.swift")
        XCTAssertTrue(chrome.contains("button.keyboardShortcut(.cancelAction)"))
        XCTAssertTrue(chrome.contains(".help(model.interfaceText(\"关闭\"))") && chrome.contains(".accessibilityLabel(model.interfaceText(\"关闭\"))"))
        for file in ["UI/NodeSheet.swift", "UI/BackupSheets.swift", "UI/PreferencesSheet.swift"] {
            let text = try source(file)
            for footer in text.components(separatedBy: "var footer: some View {").dropFirst() {
                let body = footer.components(separatedBy: "\n    }\n").first ?? footer
                for line in body.split(separator: "\n") where line.contains("Button(\"取消\")") {
                    XCTAssertTrue(line.contains(".keyboardShortcut(.cancelAction)"), "\(file): \(line)")
                }
                if body.contains("Button(\"取消\")") {
                    let accountEntry = try source("UI/AccountEntrySheet.swift")
                    XCTAssertTrue(text.contains("closeBindsEscape: !footerHasCancel")
                        || (file == "UI/BackupSheets.swift" && accountEntry.contains("closeBindsEscape: !footerHasCancel")),
                        "\(file): × must yield Esc to 取消")
                }
            }
        }
    }

    /// 4. No button hidden until hovered.
    func testSourceLintNoHoverOnlyButtons() throws {
        let hidden = try NSRegularExpression(pattern: #"\.opacity\([^()]*\?\s*1(\.0)?\s*:\s*0(\.0)?\s*\)"#)
        for (name, text) in try uiSources() {
            let lines = text.components(separatedBy: "\n")
            for (i, line) in lines.enumerated()
            where hidden.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil {
                // A selection checkmark image may fade; a control may not.
                let context = lines[max(0, i - 4)...i].joined(separator: "\n")
                XCTAssertTrue(context.contains("Image(systemName: \"checkmark\")"), "\(name):\(i + 1): \(line)")
            }
        }
    }

    /// 5. Glossary (docs/ux/README.md §9): typos stay out.
    func testSourceLintGlossary() throws {
        for (name, text) in try uiSources() {
            for typo in ["原共有"] { XCTAssertFalse(text.contains(typo), "\(name): \(typo)") }
        }
        XCTAssertTrue(try source("UI/BackupSheets.swift").contains("原共享项目文件夹："))
        // 已暂停联网 has one source (AccountPhase.pausedDisconnected.label): no copy that could drift.
        for (name, text) in try uiSources() {
            XCTAssertFalse(text.contains("\"已暂停联网\"") || text.contains("\"已暂停\""), "\(name): use AccountPhase.pausedDisconnected.label")
        }
        XCTAssertFalse(try source("AppDelegate.swift").contains("\"已暂停\""))
    }

    /// The statement a modifier chain belongs to: from `start` through the following `.modifier` lines.
    private func chain(_ lines: [String], from start: Int) -> String {
        var end = start + 1
        var depth = lines[start].filter { $0 == "(" }.count - lines[start].filter { $0 == ")" }.count
        while end < lines.count {
            let trimmed = lines[end].trimmingCharacters(in: .whitespaces)
            guard depth > 0 || trimmed.hasPrefix(".") else { break }
            depth += lines[end].filter { $0 == "(" }.count - lines[end].filter { $0 == ")" }.count
            end += 1
        }
        return lines[start..<end].joined(separator: "\n")
    }

    /// 6. A Toggle that hides its label still tells VoiceOver what it switches.
    func testSourceLintHiddenToggleLabels() throws {
        for (name, text) in try uiSources() {
            let lines = text.components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.contains("Toggle(") {
                let statement = chain(lines, from: i)
                guard statement.contains(".labelsHidden()") else { continue }
                // A titled Toggle("两跳") still reads its title; an empty or view-built label needs one.
                let titled = line.range(of: #"Toggle\("[^"]+""#, options: .regularExpression) != nil
                XCTAssertTrue(titled || statement.contains(".accessibilityLabel("),
                              "\(name):\(i + 1): labelsHidden() Toggle needs a title or .accessibilityLabel")
            }
        }
    }

    /// 7. Every custom segmented control marks its selected segment for VoiceOver.
    func testSourceLintSegmentedControlsAreSelectable() throws {
        var controls: [String] = []
        for (_, text) in try uiSources() {
            for s in structs(in: text) where s.name.contains("Segmented") && s.body.contains("Button") {
                controls.append(s.name)
                XCTAssertTrue(s.body.contains(".accessibilityAddTraits(active ? .isSelected : [])"),
                              "\(s.name): segments need .accessibilityAddTraits(.isSelected)")
            }
        }
        XCTAssertEqual(Set(controls), ["CCSegmented"])
    }

    /// 8. Native macOS 26/27 adaptive chrome & SDK stamping (docs/ux/README.md §10).
    func testSourceLintNativeAdaptiveChrome() throws {
        let appDelegate = try source("AppDelegate.swift")
        XCTAssertTrue(appDelegate.contains("NSHostingController("), "use NSHostingController for unified toolbar bridging")
        XCTAssertTrue(appDelegate.contains("sceneBridgingOptions"), "bridge SwiftUI toolbars & title")
        XCTAssertTrue(appDelegate.contains("toolbarStyle = .unified"))

        // Strip `#if DEBUG ... #endif` blocks before checking for hardcoded light appearance.
        let debugBlock = try NSRegularExpression(pattern: #"#if DEBUG[\s\S]*?#endif"#)
        let nonDebugAppDelegate = debugBlock.stringByReplacingMatches(
            in: appDelegate, range: NSRange(location: 0, length: (appDelegate as NSString).length), withTemplate: "")
        XCTAssertFalse(nonDebugAppDelegate.contains("NSAppearance(named: .aqua)"),
                       "AppDelegate must follow system Light/Dark appearance outside #if DEBUG preview")

        for (name, text) in try uiSources() {
            let nonDebugText = debugBlock.stringByReplacingMatches(
                in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
            XCTAssertFalse(nonDebugText.contains("NSAppearance(named: .aqua)"), "\(name): no hardcoded .aqua appearance")
            XCTAssertFalse(nonDebugText.contains(".environment(\\.colorScheme, .light)"),
                           "\(name): popovers and views must adapt to system color scheme")
        }

        let rootView = try source("UI/RootView.swift")
        XCTAssertTrue(rootView.contains("NavigationSplitView("), "RootView must use native NavigationSplitView")
        XCTAssertTrue(rootView.contains("WorkspaceTabs(rt: rt)"))
        let moreMenuSection = rootView.components(separatedBy: "struct MoreMenu:").last ?? ""
        let triggerSection = moreMenuSection.components(separatedBy: "static func menuSubtitle").first ?? ""
        XCTAssertTrue(triggerSection.contains("Menu {"), "MoreMenu trigger must use native Menu")
        XCTAssertFalse(triggerSection.contains(".popover("), "MoreMenu trigger must not fall back to fake .popover")
        XCTAssertTrue(triggerSection.contains("Self.menuSubtitle(for: item)"), "native Menu items surface disabled reasons & code subtitles")

        let entrySheet = try source("UI/AccountEntrySheet.swift")
        let entryTrailing = entrySheet
            .components(separatedBy: "trailingAccessory: {").dropFirst().first?
            .components(separatedBy: ".onChange(").first ?? ""
        XCTAssertFalse(entryTrailing.contains("restoreLink"),
                       "AccountEntrySheet places 恢复备份 in bottom-left footer, not header trailingAccessory")

        let buildScript = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../scripts/build-app.sh").standardizedFileURL,
            encoding: .utf8
        )
        XCTAssertTrue(buildScript.contains("vtool -set-build-version macos"), "build-app.sh must stamp actual macOS SDK version")
        XCTAssertTrue(buildScript.contains("otool -l"), "build-app.sh must verify LC_BUILD_VERSION sdk stamp")
    }

    func testSourceLintBackupRemovesManualNodeToggles() throws {
        let backupSheets = try source("UI/BackupSheets.swift")
        XCTAssertFalse(backupSheets.contains("包含节点凭据"))
        XCTAssertFalse(backupSheets.contains("不使用备份中的节点"))
        XCTAssertTrue(backupSheets.contains("RestoreSheetSpec.failedNodeNote"))
    }

    func testWorkspaceHeaderUsesAccountOperationGate() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.offline))
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        XCTAssertEqual(rt.workspaceToolbarStatus, "已关机")
        XCTAssertNil(PowerControlSpec.disabledReason(vmState: rt.vmState, lifecycleRefusal: rt.lifecycleRefusal))

        let permit = try XCTUnwrap(rt.beginOperation(.reset))
        defer { rt.finishOperation(permit) }
        XCTAssertNotNil(PowerControlSpec.disabledReason(vmState: rt.vmState, lifecycleRefusal: rt.lifecycleRefusal))
        XCTAssertFalse(AppModel.canSelectTab(.browser, hasAccount: true, lifecycleRefusal: rt.lifecycleRefusal, sheetOpen: false))
    }

    func testPreviewModeRejectsNonTempRoots() throws {
        let env = ["CCH_UI_PREVIEW": "1"]
        let fm = FileManager.default
        let releaseHome = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/cchouse")
        let devHome = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/cchouse-dev")
        XCTAssertFalse(AppModel.isSafeUIPreviewRoot(releaseHome, environment: env, devBuild: true))
        XCTAssertFalse(AppModel.isSafeUIPreviewRoot(devHome, environment: env, devBuild: true))
        XCTAssertNotNil(AppDelegate.uiPreviewRefusal(root: releaseHome, environment: env, devBuild: true))
        XCTAssertNotNil(AppDelegate.uiPreviewRefusal(root: devHome, environment: env, devBuild: true))
        XCTAssertNil(AppDelegate.uiPreviewRefusal(root: releaseHome, environment: [:], devBuild: true))

        let tmpRoot = URL(fileURLWithPath: "/private/tmp/cchouse-ux-audit-safe-\(UUID().uuidString)")
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        // Plain temp directory without explicit opt-in marker must be rejected.
        XCTAssertFalse(AppModel.isSafeUIPreviewRoot(tmpRoot, environment: env, devBuild: true))
        XCTAssertNotNil(AppDelegate.uiPreviewRefusal(root: tmpRoot, environment: env, devBuild: true))

        // Symlink marker must also be rejected.
        let outsideMarker = URL(fileURLWithPath: "/private/tmp/cchouse-marker-target-\(UUID().uuidString)")
        try AppModel.uiPreviewMarkerContent.write(to: outsideMarker, atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(at: outsideMarker) }
        let markerURL = tmpRoot.appendingPathComponent(AppModel.uiPreviewMarkerName)
        try fm.createSymbolicLink(at: markerURL, withDestinationURL: outsideMarker)
        XCTAssertFalse(AppModel.isSafeUIPreviewRoot(tmpRoot, environment: env, devBuild: true))
        XCTAssertNotNil(AppDelegate.uiPreviewRefusal(root: tmpRoot, environment: env, devBuild: true))

        // Regular marker passes only in devBuild with CCH_UI_PREVIEW=1 and clean tree.
        try fm.removeItem(at: markerURL)
        try (AppModel.uiPreviewMarkerContent + "\n").write(to: markerURL, atomically: true, encoding: .utf8)
        XCTAssertFalse(AppModel.isSafeUIPreviewRoot(tmpRoot, environment: env, devBuild: false))
        XCTAssertFalse(AppModel.isSafeUIPreviewRoot(tmpRoot, environment: [:], devBuild: true))
        XCTAssertNotNil(AppDelegate.uiPreviewRefusal(root: tmpRoot, environment: env, devBuild: false))
        XCTAssertNil(AppDelegate.uiPreviewRefusal(root: tmpRoot, environment: [:], devBuild: true))
        XCTAssertTrue(AppModel.isSafeUIPreviewRoot(tmpRoot, environment: env, devBuild: true))
        XCTAssertNil(AppDelegate.uiPreviewRefusal(root: tmpRoot, environment: env, devBuild: true))

        // Real secrets/ directory under temp must be rejected.
        let secretsDir = tmpRoot.appendingPathComponent("secrets")
        try fm.createDirectory(at: secretsDir, withIntermediateDirectories: true)
        XCTAssertFalse(AppModel.isSafeUIPreviewRoot(tmpRoot, environment: env, devBuild: true))
        XCTAssertNotNil(AppDelegate.uiPreviewRefusal(root: tmpRoot, environment: env, devBuild: true))

        // Real accounts/*/disk.raw under temp must be rejected.
        try fm.removeItem(at: secretsDir)
        let acctDir = tmpRoot.appendingPathComponent("accounts/cc01")
        try fm.createDirectory(at: acctDir, withIntermediateDirectories: true)
        try Data([0]).write(to: acctDir.appendingPathComponent("disk.raw"))
        XCTAssertFalse(AppModel.isSafeUIPreviewRoot(tmpRoot, environment: env, devBuild: true))
        XCTAssertNotNil(AppDelegate.uiPreviewRefusal(root: tmpRoot, environment: env, devBuild: true))
    }

    func testNativeMoreMenuSubtitlesAndDisabledReasons() {
        let stoppedIdle = MoreMenuSpec.derive(vmState: .stopped, lifecycleRefusal: nil, operationStatus: nil,
                                              cliInstalled: false, attachCommand: "cch attach cc01",
                                              showsDefaultControls: true, isDefault: false,
                                              baseAvailable: true, baseWorking: false)
        let restartIdle = stoppedIdle.entries.compactMap { entry -> MoreMenuSpec.Item? in
            if case .item(let i) = entry, i.action == .restart { return i }
            return nil
        }.first
        XCTAssertEqual(restartIdle.flatMap(MoreMenu.menuSubtitle(for:)), "已关机")

        let busy = MoreMenuSpec.derive(vmState: .stopped, lifecycleRefusal: "正在重置账号环境", operationStatus: "正在重置…",
                                       cliInstalled: false, attachCommand: "cch attach cc01",
                                       showsDefaultControls: true, isDefault: false,
                                       baseAvailable: true, baseWorking: false)
        let deleteItem = busy.entries.compactMap { entry -> MoreMenuSpec.Item? in
            if case .item(let i) = entry, i.action == .delete { return i }
            return nil
        }.first
        XCTAssertEqual(deleteItem.flatMap(MoreMenu.menuSubtitle(for:)), "正在重置账号环境")

        let cliReady = MoreMenuSpec.derive(vmState: .stopped, lifecycleRefusal: nil, operationStatus: nil,
                                           cliInstalled: true, attachCommand: "cch attach claude",
                                           showsDefaultControls: false, isDefault: false,
                                           baseAvailable: true, baseWorking: false)
        let copyItem = cliReady.entries.compactMap { entry -> MoreMenuSpec.Item? in
            if case .item(let i) = entry, i.action == .copyCommand { return i }
            return nil
        }.first
        XCTAssertEqual(copyItem.flatMap(MoreMenu.menuSubtitle(for:)), "cch attach claude")
    }

    // MARK: snapshots (CCH_UPDATE_SHOTS=1)

    func testRenderPreferencesUpdateRateLimited() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        try shot("preferences-update-rate-limited",
                 PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache,
                                  previewUpdate: .rateLimited(UpdateChecker.releasesPageURL, retryAfterSeconds: 60),
                                  previewCLIStatus: .notInstalled, previewUsage: Self.usageFixture),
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

    private func accessibleControl(_ identifier: String, in view: NSView) -> AnyObject? {
        _ = (NSApp as NSObject).perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                       with: true as NSNumber, with: "AXEnhancedUserInterface")
        var pending: [AnyObject] = [view]
        var seen = Set<ObjectIdentifier>()
        while let node = pending.popLast() {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            if node.accessibilityIdentifier?() == identifier { return node }
            pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return nil
    }

    func testRenderNodeProbeWithoutHistory() throws {
        var config = fixtureAccount(.fixedNode)
        config.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                             keychainRef: AccountConfig.keychainRef(for: config.id))
        let (model, root) = try makeModel(readyBase: true, account: config)
        defer { dispose(model, root) }
        let runtime = try XCTUnwrap(model.selected)
        XCTAssertNil(runtime.config.lastProbe)
        let stopped = host(NodeCard(rt: runtime), model: model)
        XCTAssertNil(accessibleControl("network.probe", in: stopped))
        runtime.applyUIPreviewState(mode: .fixedNode, claude: nil)
        let online = host(NodeCard(rt: runtime), model: model)
        let probe = try XCTUnwrap(accessibleControl("network.probe", in: online), "First probe must be available without history")
        XCTAssertEqual(probe.isAccessibilityEnabled?(), true)
        try shot("network-no-probe-history", NodeCard(rt: runtime), model: model, canvas: CGSize(width: 360, height: 180))
    }

    func testRenderWorkspaceStartingEnglish() throws {
        let (model, root) = try makeModel(account: fixtureAccount())
        defer { dispose(model, root) }
        let runtime = try XCTUnwrap(model.selected)
        defer { runtime.teardown(error: nil) }
        let instance = runtime.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        XCTAssertEqual(runtime.vmState, .running)
        XCTAssertTrue(runtime.awaitingGuestStartup)
        let window = firstUseWindow(model)
        defer { window.orderOut(nil) }
        let view = try XCTUnwrap(window.contentView)
        let sidebar = try XCTUnwrap(accessibleControl(SidebarRow.accessibilityIdentifier(runtime.id), in: view))
        XCTAssertEqual(sidebar.accessibilityLabel?(), runtime.config.displayName + "，Starting…")
        _ = try location(of: "Starting", in: window)
        try shot("workspace-starting-english", RootView(), model: model, canvas: CGSize(width: 940, height: 600))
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
        XCTAssertEqual(runtime.workspaceSidebarStatus, "未响应")
        XCTAssertEqual(runtime.workspaceToolbarStatus, "未响应")
        XCTAssertEqual(runtime.workspaceStatusDot, Palette.grayDot)
        XCTAssertFalse(runtime.workspaceStatusHalo)
        XCTAssertNil(runtime.workspaceBootOverlay(for: .browser))
        try shot("workspace-startup-unconfirmed", RootView(), model: model, canvas: CGSize(width: 940, height: 600))
    }

    /// Locate a visible English button in the real offscreen window. Send clicks only to that window.
    private func location(of text: String, in window: NSWindow, recognitionLevel: VNRequestTextRecognitionLevel? = nil) throws -> NSPoint {
        let view = try XCTUnwrap(window.contentView)
        settle(view)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let cgImage = try XCTUnwrap(bitmap.cgImage)
        // Accurate recognizes the small English labels on CI. Some newer Vision/device
        // combinations cannot initialize that model, so retain fast as a real-text fallback.
        let levels: [VNRequestTextRecognitionLevel] = recognitionLevel.map { [$0] } ?? [.accurate, .fast]
        var observed: [String] = []
        for (index, level) in levels.enumerated() {
            let recognition = VNRecognizeTextRequest()
            recognition.recognitionLevel = level
            recognition.recognitionLanguages = ["en-US"]
            do { try VNImageRequestHandler(cgImage: cgImage).perform([recognition]) }
            catch {
                if index == levels.count - 1 { throw error }
                continue
            }
            let matches = (recognition.results ?? []).compactMap { result -> (String, CGRect)? in
                guard let line = result.topCandidates(1).first?.string else { return nil }
                observed.append(line)
                return line.localizedCaseInsensitiveContains(text) ? (line, result.boundingBox) : nil
            }
            if let box = matches.min(by: { $0.0.count < $1.0.count })?.1 {
                return NSPoint(x: box.midX * view.bounds.width, y: box.midY * view.bounds.height)
            }
        }
        XCTFail("Missing visible text: " + text + "; recognized: " + observed.joined(separator: "; "))
        throw NSError(domain: "UXVisibleText", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }

    private func click(_ text: String, in window: NSWindow) throws {
        let point = try location(of: text, in: window)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        window.sendEvent(try event(.mouseMoved))
        window.sendEvent(try event(.leftMouseDown))
        window.sendEvent(try event(.leftMouseUp))
        settle(try XCTUnwrap(window.contentView))
    }

    private func firstUseWindow(_ model: AppModel) -> NSWindow {
        model.setInterfaceLanguage("en")
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 1050, height: 650),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host(RootView(), model: model)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func proxySheetWindow<V: View>(_ view: V, model: AppModel) -> NSWindow {
        let content = host(view, model: model)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: content.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        settle(content)
        return window
    }

    func testRenderEnglishProxySheetsFollowSidebarLanguage() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        model.setInterfaceLanguage("en")
        for expanded in [false, true] {
            let wizard = NodeWizard(model: model, kind: .new, prefill: nil)
            wizard.relayExpanded = expanded
            let sheet = AccountEntrySheet(wizard: wizard, restoreFlow: RestoreFlow(model: model))
            let window = proxySheetWindow(sheet, model: model)
            defer { window.orderOut(nil) }
            XCTAssertNil(accessibleControl("interface.language", in: try XCTUnwrap(window.contentView)), "Language belongs in the sidebar footer")
            for text in ["New account", "Dedicated proxy", "Mac network", "Offline", "Name", "Account 1",
                         "Proxy link", "Get a dedicated proxy", "Paste a proxy link", "Advanced", "Restore backup"] {
                _ = try location(of: text, in: window)
            }
            let check = try XCTUnwrap(accessibleControl("proxy.check", in: try XCTUnwrap(window.contentView)))
            XCTAssertEqual(check.accessibilityLabel?(), "Check")
            XCTAssertEqual(check.isAccessibilityEnabled?(), false)
            if expanded {
                for text in ["Relay proxy", "Paste a relay proxy link", "Connection order"] { _ = try location(of: text, in: window) }
            }
            try shot(expanded ? "node-new-english-relay" : "node-new-english", sheet, model: model)
        }
        for mode: NetworkMode in [.hostDirect, .offline] {
            let runtime = AccountRuntime(config: fixtureAccount(mode), store: model.store)
            let sheet = NodeSheet(wizard: NodeWizard(model: model, kind: .replace(runtime), prefill: nil))
            let window = proxySheetWindow(sheet, model: model)
            defer { window.orderOut(nil) }
            XCTAssertNil(accessibleControl("interface.language", in: try XCTUnwrap(window.contentView)))
            for text in ["Bind proxy", "After binding", "networking pauses", "cannot switch back", "Proxy link", "Advanced"] {
                _ = try location(of: text, in: window)
            }
            let check = try XCTUnwrap(accessibleControl("proxy.check", in: try XCTUnwrap(window.contentView)))
            XCTAssertEqual(check.accessibilityLabel?(), "Check")
            XCTAssertEqual(check.isAccessibilityEnabled?(), false)
            try shot(mode == .hostDirect ? "node-bind-hostdirect-english" : "node-bind-offline-english", sheet, model: model)
        }
    }

    func testRenderSamePathToastEnglish() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.hostDirect))
        defer { dispose(model, root) }
        model.setInterfaceLanguage("en")
        model.showToast("同路径设置已更新；已打开的终端会话请重新 cd 或重开会话", duration: 30)
        let window = firstUseWindow(model)
        defer { window.orderOut(nil) }
        _ = try location(of: "Same-path setting updated", in: window)
        try shot("workspace-samepath-toast-english", RootView(), model: model, canvas: CGSize(width: 1120, height: 730))
        model.showToast("%@ 已关机", arguments: ["Claude Code 已更新到 2.0"], duration: 30)
        XCTAssertEqual(model.toast?.message, "Claude Code 已更新到 2.0 已关机", "Raw event text stays unchanged")
        let toast = try XCTUnwrap(model.toast)
        XCTAssertEqual(model.interfaceFormat(try XCTUnwrap(toast.localizationKey), arguments: toast.arguments),
                       "Claude Code 已更新到 2.0 shut down")
    }

    func testEnglishCreatedFailureOnlyCloses() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        model.setInterfaceLanguage("en")
        let wizard = NodeWizard(model: model, kind: .new, prefill: nil)
        wizard.phase = .failed("已创建，但启动失败：缺少检测组件")
        let window = proxySheetWindow(NodeSheet(wizard: wizard), model: model)
        defer { window.orderOut(nil) }
        _ = try location(of: "Account created", in: window)
        var labels: [String] = []
        var pending: [AnyObject] = [try XCTUnwrap(window.contentView)]
        var seen = Set<ObjectIdentifier>()
        while let node = pending.popLast() {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            if node.accessibilityRole?() == .button, let label = node.accessibilityLabel?() { labels.append(label) }
            pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        XCTAssertTrue(labels.contains("Close"))
        XCTAssertFalse(labels.contains("Back"))
        XCTAssertFalse(labels.contains("Create"))
    }

    func testLanguageMenuOffersThreeDirectChoices() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("NSHostingMenu requires macOS 14.4") }
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        for language in ["zh", "en", "system"] {
            model.setInterfaceLanguage(language)
            let hostMenu = NSHostingMenu(rootView: InterfaceLanguagePicker().environmentObject(model))
            hostMenu.update()
            let menu = try XCTUnwrap(hostMenu.items.first?.submenu)
            menu.update()
            let choices = menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }
            let system = model.words("跟随系统", "System default")
            XCTAssertEqual(choices.map(\.title), [system, "简体中文", "English"])
            XCTAssertTrue(choices.allSatisfy { $0.submenu == nil })
            let selected = language == "zh" ? "简体中文" : (language == "en" ? "English" : system)
            XCTAssertEqual(choices.filter { $0.state == .on }.map(\.title), [selected])
        }
    }

    func testFirstUseNameUsesTheInterfaceLanguage() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        let wizard = model.firstWizard
        model.setInterfaceLanguage("en")
        XCTAssertEqual(wizard.displayName, "Account 1")
        XCTAssertEqual(wizard.suggestedName, "Account 1")
        wizard.name = String(repeating: "x", count: 41)
        XCTAssertEqual(wizard.nameError, "Use 40 characters or fewer.")
        wizard.name = "自定义工作"
        model.setInterfaceLanguage("zh")
        XCTAssertEqual(wizard.displayName, "自定义工作")
        model.setInterfaceLanguage("en")
        XCTAssertEqual(wizard.displayName, "自定义工作")
        wizard.name = ""
        model.setInterfaceLanguage("zh")
        XCTAssertEqual(wizard.displayName, "账号 1")
    }

    func testWorkspaceLanguageControlStaysInFooter() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.hostDirect))
        defer { dispose(model, root) }
        let window = firstUseWindow(model)
        defer { window.orderOut(nil) }
        let language = try location(of: "Language", in: window, recognitionLevel: .fast)
        XCTAssertLessThan(language.y, 48, "Language belongs below the new-account action in the sidebar footer")
    }

    func testFirstUseSampleInteractions() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        model.firstUseStage = .preview
        let window = firstUseWindow(model)
        defer { window.orderOut(nil) }
        try click("Open Claude web", in: window)
        try click("View sample conversation", in: window)
        _ = try location(of: "launch checklist", in: window)
        try click("Overview", in: window)
        try click("Open terminal", in: window)
        try click("Run sample command", in: window)
        _ = try location(of: "checklist.md", in: window)
        try click("Overview", in: window)
        try click("launch-notes", in: window)
        _ = try location(of: "checklist.md", in: window)
        try click("Back to setup", in: window)
        XCTAssertEqual(model.firstUseStage, .welcome)
        XCTAssertTrue(model.runtimes.isEmpty)
        XCTAssertNil(model.global.firstEnvironment)
        XCTAssertFalse(model.baseSetup.isWorking)
    }

    func testFirstUsePausedDownloadCanGoBack() throws {
        let (model, root) = try makeModel(pausedDownload: true)
        defer { dispose(model, root) }
        model.firstWizard.name = "Design"
        model.firstWizard.netMode = .offline
        model.rememberFirstUse(restore: false, confirmed: true)
        XCTAssertEqual(model.firstUseStage, .progress)
        XCTAssertTrue(model.baseSetup.downloadPaused)
        let window = firstUseWindow(model)
        defer { window.orderOut(nil) }
        _ = try location(of: "saved partial", in: window)
        try click("Back to review", in: window)
        XCTAssertEqual(model.firstUseStage, .review)
        let draft = try XCTUnwrap(model.store.loadState().firstEnvironment)
        XCTAssertFalse(draft.confirmed)
        XCTAssertEqual(draft.name, "Design")
        XCTAssertEqual(draft.network, .offline)
        try click("Back", in: window)
        XCTAssertEqual(model.firstUseStage, .configure)
        XCTAssertEqual(model.firstWizard.name, "Design")
        XCTAssertTrue(model.baseSetup.downloadPaused)
        XCTAssertTrue(ComponentDownloader.hasPartials(in: model.store.paths))
        XCTAssertFalse(model.baseSetup.isWorking)
    }

    func testFirstUseLegacyInterruptedPreparationCompletes() throws {
        let (model, root) = try makeModel(pausedDownload: true)
        defer { dispose(model, root) }
        XCTAssertNil(model.global.firstEnvironment)
        XCTAssertEqual(model.firstUseStage, .progress)
        model.setupFinished(false)
        XCTAssertEqual(model.firstUseStage, .progress, "Failure keeps the resumable progress page")
        // Model the preparation commit using verified fixture files, without any network or VM.
        let (prepared, preparedRoot) = try makeModel(readyBase: true)
        defer { dispose(prepared, preparedRoot) }
        let target = model.store.paths, source = prepared.store.paths
        try FileManager.default.createDirectory(at: target.claudeVersionsDir, withIntermediateDirectories: true)
        for (from, to) in [(source.baseDisk, target.baseDisk), (source.baseEFI, target.baseEFI),
                           (source.baseManifest, target.baseManifest), (source.claudeCurrentFile, target.claudeCurrentFile)] {
            try FileManager.default.copyItem(at: from, to: to)
        }
        try FileManager.default.copyItem(at: source.claudeVersionsDir.appendingPathComponent("2.1.1"),
                                         to: target.claudeVersionsDir.appendingPathComponent("2.1.1"))
        model.claudeCache.refresh()
        model.setupFinished(true)
        XCTAssertEqual(model.firstUseStage, .welcome, "Legacy preparation has no account intent to resume")
        XCTAssertTrue(model.showsFirstUse)
        XCTAssertNil(model.sheet)
        XCTAssertNil(model.global.firstEnvironment)
        XCTAssertTrue(model.canCreateAccount)
        XCTAssertFalse(model.baseSetup.isWorking)
    }

    func testFirstUseDraftAndConsent() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        XCTAssertTrue(model.showsFirstUse)
        model.firstWizard.name = "Design"
        model.firstWizard.netMode = .offline
        model.firstWizard.exit = "fixture-only-not-a-proxy"
        model.setInterfaceLanguage("en")
        model.firstUseStage = .review
        model.rememberFirstUse(restore: false)
        XCTAssertFalse(model.baseSetup.isWorking)
        XCTAssertTrue(model.runtimes.isEmpty)
        let saved = model.store.loadState()
        XCTAssertEqual(saved.interfaceLanguage, "en")
        XCTAssertEqual(saved.firstEnvironment?.name, "Design")
        XCTAssertEqual(saved.firstEnvironment?.network, .offline)
        XCTAssertEqual(saved.firstEnvironment?.confirmed, false)
        let json = String(decoding: try Data(contentsOf: model.store.paths.stateFile), as: UTF8.self)
        XCTAssertFalse(json.contains(model.firstWizard.exit))
        model.firstUseStage = .welcome
        model.confirmFirstUse()
        XCTAssertFalse(model.baseSetup.isWorking)
        XCTAssertEqual(model.global.firstEnvironment?.confirmed, false)
    }

    func testFirstUseAddedAccountClearsDraft() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        model.firstWizard.name = "Draft"
        model.rememberFirstUse(restore: false)
        let config = fixtureAccount(.offline)
        try model.store.save(config)
        _ = model.added(config)
        XCTAssertFalse(model.showsFirstUse)
        XCTAssertNil(model.global.firstEnvironment)
    }

    func testFirstUseReturnsToWelcomeAfterDeletingLastAccount() async throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.offline))
        defer { dispose(model, root) }
        XCTAssertFalse(model.showsFirstUse)
        model.firstUseStage = .review
        model.delete(try XCTUnwrap(model.selected))
        let deadline = ContinuousClock.now + .seconds(2)
        while !model.runtimes.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.runtimes.isEmpty)
        XCTAssertTrue(model.showsFirstUse, "Deleting the last account returns to the product guide")
        XCTAssertEqual(model.firstUseStage, .welcome)
        XCTAssertNil(model.global.firstEnvironment)
        XCTAssertTrue(model.canCreateAccount)
        XCTAssertFalse(model.baseSetup.isWorking)
        let (reopened, reopenedRoot) = try makeModel(readyBase: true, state: model.store.loadState())
        defer { dispose(reopened, reopenedRoot) }
        XCTAssertTrue(reopened.showsFirstUse)
        XCTAssertEqual(reopened.firstUseStage, .welcome)
        XCTAssertTrue(reopened.canCreateAccount)
        XCTAssertFalse(reopened.baseSetup.isWorking)
    }

    func testFirstUseIgnoresLegacyCompletionState() throws {
        let saved = try JSONDecoder().decode(GlobalState.self, from: Data(#"{"first_use_completed":true,"interface_language":"en"}"#.utf8))
        let (model, root) = try makeModel(readyBase: true, state: saved)
        defer { dispose(model, root) }
        XCTAssertTrue(model.showsFirstUse, "No accounts always shows the guide, including older preview state")
        XCTAssertEqual(model.firstUseStage, .welcome)
        XCTAssertEqual(model.global.interfaceLanguage, "en")
        XCTAssertFalse(model.baseSetup.isWorking)
    }

    func testRenderFirstUsePreparedRuntime() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        let canvas = CGSize(width: 1050, height: 650)
        model.setInterfaceLanguage("zh")
        try shot("first-use-empty-runtime-ready", RootView(), model: model, canvas: canvas)
        model.setInterfaceLanguage("en")
        try shot("first-use-empty-runtime-ready-english", RootView(), model: model, canvas: canvas)
        model.setInterfaceLanguage("zh")
        model.firstUseStage = .configure
        try shot("first-use-runtime-ready", RootView(), model: model, canvas: canvas)
        model.firstUseStage = .review
        try shot("first-use-runtime-ready-review", RootView(), model: model, canvas: canvas)
        model.setInterfaceLanguage("en")
        try shot("first-use-runtime-ready-review-english", RootView(), model: model, canvas: canvas)
    }

    func testFirstUseContinuesWithPreparedRuntime() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        XCTAssertTrue(model.showsFirstUse, "A prepared runtime does not complete the first environment")
        XCTAssertEqual(model.firstUseStage, .welcome)
        XCTAssertTrue(model.canCreateAccount)
        XCTAssertFalse(model.baseSetup.isWorking, "Reusing a prepared runtime must not start another download")
    }

    func testFirstUseCancelledRestoreKeepsGuide() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        model.rememberFirstUse(restore: true)
        model.firstUseStage = .review
        model.confirmFirstUse()
        model.sheet = nil
        XCTAssertTrue(model.showsFirstUse)
        XCTAssertEqual(model.global.firstEnvironment?.restore, true)
        XCTAssertEqual(model.firstUseStage, .review)
        XCTAssertTrue(model.runtimes.isEmpty)
        XCTAssertFalse(model.baseSetup.isWorking)
    }

    func testFirstUseFailedCreationKeepsDraft() async throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        model.firstWizard.name = "Draft"
        model.firstWizard.netMode = .offline
        model.firstWizard.exit = "fixture-private-proxy-value"
        model.rememberFirstUse(restore: false)
        model.firstUseStage = .review
        model.store.closeAccountWrites()
        model.confirmFirstUse()
        let deadline = ContinuousClock.now + .seconds(2)
        while case .building = model.firstWizard.phase, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = model.firstWizard.phase else { return XCTFail("Expected the refused account write") }
        XCTAssertTrue(model.runtimes.isEmpty)
        XCTAssertTrue(model.showsFirstUse)
        XCTAssertEqual(model.global.firstEnvironment?.name, "Draft")
        model.sheet = nil
        XCTAssertEqual(model.firstUseStage, .configure)
        XCTAssertEqual(model.firstWizard.name, "Draft")
        XCTAssertEqual(model.firstWizard.netMode, .offline)
        let saved = try String(contentsOf: model.store.paths.stateFile)
        XCTAssertFalse(saved.contains("fixture-private-proxy-value"))
        let (reopened, reopenedRoot) = try makeModel(readyBase: true, state: model.store.loadState())
        defer { dispose(reopened, reopenedRoot) }
        XCTAssertTrue(reopened.showsFirstUse)
        XCTAssertEqual(reopened.firstWizard.name, "Draft")
        XCTAssertEqual(reopened.firstWizard.netMode, .offline)
    }

    func testFirstUseRestoreAfterPreparation() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        model.rememberFirstUse(restore: true)
        model.firstUseStage = .review
        model.confirmFirstUse()
        guard case .accountEntry(.restore, _)? = model.sheet else { return XCTFail("Restore sheet expected") }
        XCTAssertEqual(model.global.firstEnvironment?.restore, true)
        XCTAssertTrue(model.showsFirstUse)
        XCTAssertTrue(model.runtimes.isEmpty)
    }

    /// Sample areas large enough to survive font, antialiasing and display-scale differences.
    private func assertWelcomeArtwork(_ bitmap: NSBitmapImageRep) throws {
        let width = bitmap.pixelsWide, height = bitmap.pixelsHigh
        let pixels = try rgba(bitmap)
        var rail = 0, paper = 0, amber = 0
        for y in stride(from: 0, to: height, by: 4) {
            for x in stride(from: 0, to: width, by: 4) {
                let i = 4 * (y * width + x)
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                if x < width / 6, r < 55, g < 85, b > g + 12 { rail += 1 }
                if x > width / 3, min(r, g, b) > 235 { paper += 1 }
                if x > width / 3, r > 220, (185...233).contains(g), (140...203).contains(b),
                   r > g + 12, g > b + 24 { amber += 1 }
            }
        }
        let samples = width * height / 16
        XCTAssertGreaterThan(rail, samples / 16, "The left sidebar has a navy background")
        XCTAssertGreaterThan(paper, samples / 8, "The right panel has a light reading surface")
        XCTAssertGreaterThan(amber, samples / 2500, "The illustration includes its amber lock shield")
    }

    func testRenderFirstUseWorkspaceAndPause() throws {
        let (model, root) = try makeModel(pausedDownload: true)
        defer { dispose(model, root) }
        let size = CGSize(width: 1050, height: 650)
        model.setInterfaceLanguage("zh")
        try shot("first-use-paused", RootView(), model: model, canvas: size)
        model.firstUseStage = .preview
        try shot("first-use-sample", RootView(), model: model, canvas: size)
        let stages: [(String, BaseSetupView.Facts)] = [
            ("first-use-downloading", freshDownloading), ("first-use-paused-empty", .init(downloadPaused: true))
        ]
        model.firstUseStage = .progress
        for (name, facts) in stages {
            try shot(name, HStack(spacing: 0) {
                FirstUseSidebar().frame(width: 244)
                BaseSetupView(setup: model.baseSetup, preview: facts, backToReview: model.returnToFirstUseReview)
            }, model: model, canvas: size)
        }
    }

    func testRenderFirstUseEnglishName() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        model.setInterfaceLanguage("en")
        let wizard = model.firstWizard
        let field = NodeSheetPage(wizard: wizard).nameField.padding(24).frame(width: 456).background(Palette.cardSurface)
        try shot("first-use-name-english", field, model: model)
        wizard.name = String(repeating: "x", count: 41)
        try shot("first-use-name-error-english", NodeSheetPage(wizard: wizard).nameField.padding(24).frame(width: 456).background(Palette.cardSurface), model: model)
    }

    func testRenderFirstUse() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        model.setInterfaceLanguage("zh")
        let windowSize = CGSize(width: 1050, height: 650)
        try shot("first-use-welcome", RootView(), model: model, canvas: windowSize,
                 check: assertWelcomeArtwork)
        for (stage, name) in [(AppModel.FirstUseStage.configure, "configure"), (.review, "review")] {
            model.firstUseStage = stage
            try shot("first-use-" + name, FirstUseView(wizard: model.firstWizard), model: model, canvas: Self.pageCanvas)
        }
        model.setInterfaceLanguage("en")
        model.firstUseStage = .welcome
        try shot("first-use-english", RootView(), model: model, canvas: windowSize, check: assertWelcomeArtwork)
    }

    func testRenderShots() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        if updatingShots { try FileManager.default.createDirectory(at: Self.shotsDir, withIntermediateDirectories: true) }

        try shot("setup-page-fresh", setupView(model, freshDownloading), model: model, canvas: Self.pageCanvas)
        try shot("setup-page-paused", setupView(model, freshPaused), model: model, canvas: Self.pageCanvas)
        try shot("setup-sheet-paused", setupView(model, freshPaused, inSheet: true), model: model)
        try shot("setup-page-installing", setupView(model, freshInstalling), model: model, canvas: Self.pageCanvas)
        try shot("setup-sheet-base-failed", setupView(model, failedUpdate, inSheet: true), model: model)
        let (ready, readyRoot) = try makeModel(readyBase: true)
        defer { dispose(ready, readyRoot) }
        XCTAssertTrue(ready.canCreateAccount, "fixture: 新建账号 shows its enabled state")
        try shot("welcome-ready", WelcomeView(), model: ready, canvas: Self.pageCanvas)
        try shot("guide-sheet", GuideSheet(), model: ready)
        try shot("node-fixed-default", nodeSheet(ready, .fixedNode), model: ready)
        let converting = NodeWizard(model: ready, kind: .new, prefill: "198.51.100.77:6159:user_01:pass_01")
        try shot("node-fixed-convert", AccountEntrySheet(wizard: converting, restoreFlow: RestoreFlow(model: ready)), model: ready)
        try shot("node-fixed-advanced", nodeSheet(ready, .fixedNode, relayExpanded: true), model: ready)
        try shot("node-hostdirect", nodeSheet(ready, .hostDirect), model: ready)
        try shot("node-offline", nodeSheet(ready, .offline), model: ready)
        let checking = NodeWizard(model: ready, kind: .new, prefill: nil)
        checking.phase = .checking
        checking.steps = [.running, .waiting, .waiting]
        try shot("node-checking", AccountEntrySheet(wizard: checking, restoreFlow: RestoreFlow(model: ready)), model: ready)
        let passed = NodeWizard(model: ready, kind: .new, prefill: "socks5://192.0.2.10:1080")
        passed.phase = .passed
        let passedSteps: [NodeWizard.StepState] = [.ok("148ms"), .ok("Boston"), .ok("正常")]
        passed.steps = passedSteps
        try shot("node-passed", AccountEntrySheet(wizard: passed, restoreFlow: RestoreFlow(model: ready)), model: ready)
        let slow = NodeWizard(model: ready, kind: .new, prefill: "socks5://192.0.2.10:1080",
                              result: .init(ip: "203.0.113.42", location: "Boston", isp: "", latencyMs: 2500))
        slow.phase = .passed
        slow.steps = passedSteps
        try shot("node-passed-high-latency", AccountEntrySheet(wizard: slow, restoreFlow: RestoreFlow(model: ready)), model: ready)
        for (name, mode) in [("node-bind-hostdirect", NetworkMode.hostDirect), ("node-bind-offline", .offline)] {
            let config = fixtureAccount(mode)
            let account = AccountRuntime(config: config, store: AccountStore(paths: CCHPaths(root: readyRoot)))
            let wizard = NodeWizard(model: ready, kind: .replace(account), prefill: nil)
            let sheet = NodeSheet(wizard: wizard)
            XCTAssertLessThanOrEqual(fitting(sheet, model: ready).height, Self.sheetLimit)
            try shot(name, sheet, model: ready)
            let confirmation = NodeWizard(model: ready, kind: .replace(account), prefill: "socks5://192.0.2.10:1080")
            confirmation.phase = .passed
            confirmation.steps = passedSteps
            try shot(name + "-confirm", NodeSheet(wizard: confirmation), model: ready)
        }

        let config = fixtureAccount()
        let (workspace, workspaceRoot) = try makeModel(readyBase: true, account: config, runtimeUpdate: true)
        defer { dispose(workspace, workspaceRoot) }
        let account = try XCTUnwrap(workspace.selected)
        try shot("preferences-runtime", PreferencesSheet(setup: workspace.baseSetup, claudeCache: workspace.claudeCache,
                                                         previewCLIStatus: .notInstalled, previewUsage: Self.usageFixture),
                 model: workspace)
        try shot("preferences-cli-hint", PreferencesSheet(setup: workspace.baseSetup, claudeCache: workspace.claudeCache,
                                                          previewCLIStatus: .installed(CLIInstaller.userLink),
                                                          previewUsage: Self.usageFixture),
                 model: workspace)
        try shot("node-binding-transition", NodeCard(rt: account, previewBinding: true), model: workspace, canvas: CGSize(width: 440, height: 110))
        let busy = account
        let busyPermit = try XCTUnwrap(busy.beginOperation(.restart))
        try shot("account-menu-restarting", MoreMenu(rt: busy, previewOpen: true), model: ready)
        busy.finishOperation(busyPermit)
        try shot("welcome-disabled", WelcomeView(), model: model, canvas: Self.pageCanvas)
    }

    func testRenderBackupShots() throws {
        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        let (model, root) = try makeModel(readyBase: true, account: fixed)
        defer { dispose(model, root) }
        let runtime = try XCTUnwrap(model.selected)
        try shot("export-form", ExportBackupSheet(rt: runtime), model: model)
        try shot("export-done", ExportBackupSheet(rt: runtime, previewPhase: .done(URL(fileURLWithPath: "/tmp/audit-20261206.cchbackup"))),
                 model: model)
        try shot("restore-pick", AccountEntrySheet(model: model, mode: .restore, prefill: nil), model: model)

        let restore = RestoreFlow(model: model)
        restore.selectedURL = root.appendingPathComponent("audit-20261206.cchbackup")
        try shot("account-entry-restore",
                 AccountEntrySheet(wizard: NodeWizard(model: model, kind: .new, prefill: nil), restoreFlow: restore, mode: .restore),
                 model: model)

        let inspected = BackupUXFixture.inspected(root: root)
        XCTAssertEqual(inspected.endpointPreview, "SOCKS5 · 192.0.2.10:1080")
        let states: [(String, RestoreFlow.ProbeState)] = [
            ("restore-preview-ok", .passed(BackupUXFixture.probe)),
            ("restore-preview-failed", .failed("检测失败：代理用户名或密码错误")),
        ]
        for (name, state) in states {
            let flow = RestoreFlow(model: model, phase: .preview(inspected), probeState: state)
            flow.displayName = inspected.manifest.account.displayName
            try shot(name, AccountEntrySheet(wizard: NodeWizard(model: model, kind: .new, prefill: nil),
                                             restoreFlow: flow, mode: .restore), model: model)
        }

        var pending = fixed
        pending.proxy = .pendingBinding(for: pending.id)
        let (pendingModel, pendingRoot) = try makeModel(readyBase: true, account: pending)
        defer { dispose(pendingModel, pendingRoot) }
        let done = RestoreFlow(model: pendingModel, phase: .ready(pending.id, restoredBrowser: true))
        try shot("restore-done-pending",
                 AccountEntrySheet(wizard: NodeWizard(model: pendingModel, kind: .new, prefill: nil), restoreFlow: done, mode: .restore),
                 model: pendingModel)
    }

    private static let usageFixture = MaintenanceCenter.DiskReport(
        base: 2_400_000_000, downloads: 718_000_000, accounts: [(name: "示例账号", bytes: 1_200_000_000)])

    /// 概览 for a bound fixed node, its browser-only Claude session (with the account guestd read offline, #169),
    /// and one still waiting for its node (Issue #150 O1, #161).
    func testRenderOverviewShots() throws {
        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        fixed.lastProbe = BackupUXFixture.probe
        let (model, root) = try makeModel(readyBase: true, account: fixed)
        defer { dispose(model, root) }
        try shot("overview-fixed", OverviewView(rt: try XCTUnwrap(model.selected)), model: model, canvas: Self.pageCanvas)
        // Issues #161 / #169: Claude Code logged out while the account's browser holds a claude.ai session, in the
        // wide 2+1 layout so the browser card is shown at equal height beside the node card.
        let browser = ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserEmail: "alice@example.invalid", browserPlan: "Max")
        let wide = CGSize(width: 900, height: 600)
        XCTAssertGreaterThanOrEqual(wide.width, OverviewView.twoColumnMinWidth)
        try shot("overview-browser-session",
                 OverviewView(rt: try XCTUnwrap(model.selected), claudePreview: .init(vmState: .running, status: browser)),
                 model: model, canvas: wide)
        // The other browser sub-states in the narrow 2+1 card: a long email truncates in the middle while the
        // capsule keeps its width; email only; plan only; and nothing verified (the #161 fallback).
        let rt = try XCTUnwrap(model.selected)
        let longEmail = "alice.with.a.very.long.mailbox.name@subdomain.example.invalid"
        let states = [
            ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserEmail: longEmail, browserPlan: "Max 20x"),
            ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserEmail: "alice@example.invalid", browserPlan: "Free"),
            ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserEmail: "alice@example.invalid"),
            ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserPlan: "Team"),
            ClaudeStatus(loggedIn: false, browserLoggedIn: true),
        ]
        try shot("claude-card-browser-states",
                 VStack(spacing: 12) {
                     ForEach(states.indices, id: \.self) { index in
                         ClaudeCard(rt: rt, compact: true, preview: .init(vmState: .running, status: states[index]))
                             .fixedSize(horizontal: false, vertical: true)
                     }
                 }
                 .frame(width: 318).padding(16).background(Palette.canvas),
                 model: model)

        // Restored from a backup whose node was dropped, and the restore did not finish.
        var pending = fixtureAccount(.fixedNode)
        pending.proxy = .pendingBinding(for: pending.id)
        let (pendingModel, pendingRoot) = try makeModel(readyBase: true, account: pending)
        defer { dispose(pendingModel, pendingRoot) }
        let pendingRuntime = try XCTUnwrap(pendingModel.selected)
        try FileOps.writeAtomically(Data("pending\n".utf8),
                                    to: AccountStore(paths: CCHPaths(root: pendingRoot)).restorePendingFile(pending.id), mode: 0o600)
        pendingRuntime.refreshRestoreMarkers()
        XCTAssertTrue(pendingRuntime.restorePending)
        try shot("overview-pending", OverviewView(rt: pendingRuntime), model: pendingModel, canvas: Self.pageCanvas)
    }

    /// 终端 on a stopped account, the 节点断开 banner and the 中文输入 bar (Issue #150 B2 / B4 / e).
    func testRenderWorkspaceSchemeA() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.hostDirect))
        defer { dispose(model, root) }
        model.setInterfaceLanguage("zh")
        try shot("workspace-scheme-a", RootView(), model: model, canvas: CGSize(width: 1050, height: 700)) { bitmap in
            let width = bitmap.pixelsWide, height = bitmap.pixelsHigh
            let pixels = try self.rgba(bitmap)
            var navyRail = 0, warmEntry = 0, terminalEntry = 0
            for y in stride(from: 0, to: height, by: 4) {
                for x in stride(from: 0, to: width, by: 4) {
                    let i = 4 * (y * width + x)
                    let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                    if x < width / 6, r < 60, g < 95, b > g + 10 { navyRail += 1 }
                    if x > width / 3, r > 225, (190...243).contains(g), (140...221).contains(b), r > b + 15 { warmEntry += 1 }
                    if x > width / 3, r < 60, (30...85).contains(g), (55...125).contains(b), b > r + 20 { terminalEntry += 1 }
                }
            }
            let samples = width * height / 16
            XCTAssertGreaterThan(navyRail, samples / 10, "The real workspace uses the prototype's navy sidebar")
            XCTAssertGreaterThan(warmEntry, samples / 150, "The web entry includes its warm illustration")
            XCTAssertGreaterThan(terminalEntry, samples / 400, "The terminal entry includes its dark command illustration")
        }
    }

    func testRenderPublicShowcase() throws {
        var account = fixtureAccount(.fixedNode)
        account.displayName = "work"
        account.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                              keychainRef: AccountConfig.keychainRef(for: account.id))
        account.lastProbe = BackupUXFixture.probe
        let (model, root) = try makeModel(readyBase: true, account: account)
        defer { dispose(model, root) }
        model.setInterfaceLanguage("zh")
        let runtime = try XCTUnwrap(model.selected)
        runtime.applyUIPreviewState(mode: .fixedNode,
                                    claude: .init(loggedIn: true, email: "alice@example.invalid", plan: "Max",
                                                  rate5hPct: 28, rate7dPct: 44),
                                    externalSessions: 1, showcase: true)
        let canvas = CGSize(width: 1120, height: 730)
        try shot("showcase-overview", RootView(), model: model, canvas: canvas)
        model.tab = .terminal
        runtime.terminal.ensureOpen(cwd: "/home/claude/share/web-app")
        try shot("showcase-terminal", RootView(), model: model, canvas: canvas)
    }

    func testRenderWorkspaceChrome() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.hostDirect))
        defer { dispose(model, root) }
        model.setInterfaceLanguage("zh")
        for (name, size) in [("workspace-chrome-narrow", CGSize(width: 940, height: 650)),
                             ("workspace-chrome-wide", CGSize(width: 1180, height: 760))] {
            try shot(name, RootView(), model: model, canvas: size)
        }
        model.setInterfaceLanguage("en")
        try shot("workspace-scheme-a-english", RootView(), model: model, canvas: CGSize(width: 1180, height: 760))
        model.setInterfaceLanguage("zh")
        model.tab = .terminal
        try shot("workspace-scheme-a-terminal", RootView(), model: model, canvas: CGSize(width: 1050, height: 700))
    }

    func testRenderWorkspacePieces() throws {
        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        let (model, root) = try makeModel(readyBase: true, account: fixed)
        defer { dispose(model, root) }
        let runtime = try XCTUnwrap(model.selected)
        XCTAssertEqual(runtime.vmState, .stopped)
        try shot("terminal-stopped", TerminalTabView(rt: runtime), model: model, canvas: CGSize(width: 720, height: 420))
        try shot("banner-disconnect", DisconnectBanner(rt: runtime).frame(width: 720), model: model)
        try shot("ime-bar", IMEBar().padding(24).background(Color(hex: 0xFAF9F6)), model: model)

        var pending = fixtureAccount(.fixedNode)
        pending.proxy = .pendingBinding(for: pending.id)
        let (pendingModel, pendingRoot) = try makeModel(readyBase: true, account: pending)
        defer { dispose(pendingModel, pendingRoot) }
        let pendingRuntime = try XCTUnwrap(pendingModel.selected)
        XCTAssertTrue(NodeWizard.needsBinding(pendingRuntime))
        try shot("terminal-pending", TerminalTabView(rt: pendingRuntime), model: pendingModel, canvas: CGSize(width: 720, height: 420))
    }

    func testRenderWorkspaceResetLocked() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }
        let runtime = try XCTUnwrap(model.selected)
        let permit = try XCTUnwrap(runtime.beginOperation(.reset))
        defer { runtime.finishOperation(permit) }
        model.setTab(.browser)
        XCTAssertEqual(model.tab, .overview)
        try shot("workspace-reset-locked", WorkspaceView(rt: runtime), model: model,
                 canvas: Self.pageCanvas)
    }

    /// Renders at the display's backing scale in the light (aqua) appearance.
    private func shot<V: View>(_ name: String, _ view: V, model: AppModel, canvas: CGSize? = nil,
                               comparePixels: Bool = false, check: ((NSBitmapImageRep) throws -> Void)? = nil) throws {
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
        try check?(rep)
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

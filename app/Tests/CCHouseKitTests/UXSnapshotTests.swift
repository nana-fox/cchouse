import AppKit
import CCHCore
import CryptoKit
import SwiftUI
import XCTest
import zlib
@testable import CCHouseKit

/// docs/ux: offscreen layout checks of the real SwiftUI views on every `swift test`. Each rendered
/// state must draw without crashing into a non-empty, non-blank bitmap; the PNG goes to a per-test
/// temporary directory that is removed afterwards. Real-app light/dark review uses scripts/ux-live-audit.sh.
@MainActor
final class UXSnapshotTests: XCTestCase {
    /// Tallest a sheet may get before the window (and a 13" screen) starts cutting it off.
    private static let sheetLimit: CGFloat = 700
    /// The main area beside the sidebar at the window's minimum size (RootView: 940 × 600).
    private static let pageCanvas = CGSize(width: 720, height: 600)
    /// Fixed backing scale factor for offscreen snapshot rendering so 1x displays never cause scale drift.
    private static let snapshotScale: CGFloat = 2

    /// Per-test scratch directory for rendered PNGs; never inside the repository.
    private var shotsDir: URL?

    // MARK: fixtures

    /// Short root under /tmp so control.sock fits a unix socket path.
    private func makeModel(readyBase: Bool = false, account: AccountConfig? = nil, runtimeUpdate: Bool = false) throws -> (AppModel, URL) {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cchux-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        if let account { try store.save(account) }
        let repoResources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources")
        if readyBase {
            let media = Data("fixture".utf8)
            let hash = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
            try media.write(to: paths.baseDisk)
            try media.write(to: paths.baseEFI)
            try BaseManifest(version: "13.20261204.1", diskID: hash, diskSHA256: hash,
                             diskSize: UInt64(media.count), efiSHA256: hash).encoded().write(to: paths.baseManifest)
            // Keep snapshots offline even when the fixture includes a real runtime manifest.
            let manifest = try Data(contentsOf: repoResources.appendingPathComponent("runtime-manifest.json"))
            let version = try JSONDecoder().decode(RuntimeManifest.self, from: manifest).claudeCode.version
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
        let model = try AppModel(paths: paths, secrets: nil, runtimeBundle: bundle)
        if runtimeUpdate { XCTAssertTrue(model.baseUpdateAvailable) }
        if readyBase { XCTAssertTrue(model.canCreateAccount) }
        return (model, root)
    }

    private func fixtureAccount(_ mode: NetworkMode = .offline) -> AccountConfig {
        AccountConfig(id: AccountID("audit")!, displayName: "示例环境", macAddress: "02:11:22:33:44:55",
                      cpus: 2, memoryMiB: 2048, network: mode, proxy: nil, machineIdB64: "AAAA")
    }

    private func dispose(_ model: AppModel, _ root: URL) {
        model.shutdownControl()
        try? FileManager.default.removeItem(at: root)
    }

    private func host<V: View>(_ view: V, model: AppModel, dark: Bool = false, displayScale: CGFloat? = nil) -> NSHostingView<AnyView> {
        let base = view
            .environmentObject(model)
            .environment(\.colorScheme, dark ? .dark : .light)
        let root: AnyView = if let displayScale {
            AnyView(base.environment(\.displayScale, displayScale))
        } else {
            AnyView(base)
        }
        let host = SnapshotHostingView(rootView: root)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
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

    private static let repoAppIcon = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Resources/AppIcon.icns").standardizedFileURL

    /// `swift test` runs without the app bundle, so Bundle.main has no AppIcon: draw the shipped app/Resources/AppIcon.icns.
    @discardableResult
    private func withRepoAppIcon<T>(_ body: () throws -> T) rethrows -> T {
        try AppBrandIcon.withLoaderForTesting({ NSImage(contentsOf: Self.repoAppIcon) }, body: body)
    }

    private func setupPage(_ model: AppModel, _ facts: BaseSetupView.Facts, icon: NSImage?) throws -> NSBitmapImageRep {
        try AppBrandIcon.withLoaderForTesting({ icon }) {
            try renderFreshBitmap(setupView(model, facts), model: model, size: Self.pageCanvas)
        }
    }

    private let freshDownloading = BaseSetupView.Facts(
        state: .working(title: "正在下载…", detail: "已准备 211 / 1031 MB（实际下载通常更少） · 下载速度 12.4 MB/s", fraction: 0.205), downloading: true)
    private let freshChecking = BaseSetupView.Facts(state: .working(title: "正在下载…", detail: nil, fraction: nil), downloading: true)
    private let freshPausing = BaseSetupView.Facts(
        state: .working(title: "正在暂停…", detail: nil, fraction: nil), cancelling: true, downloading: true)
    private let freshFailed = BaseSetupView.Facts(
        state: .failed("下载未完成，请稍后重试。", detail: "snapshot.debian.org（HTTP 503）"), hasPartial: true, downloading: true)
    private let freshInstalling = BaseSetupView.Facts(
        state: .working(title: "正在安装…", detail: nil, fraction: 0.6))
    private let freshPaused = BaseSetupView.Facts(downloadPaused: true, hasPartial: true)
    private let failedUpdate = BaseSetupView.Facts(updating: true,
        state: .failed("下载未完成，请稍后重试。", detail: "snapshot.debian.org（HTTP 503）"))

    func testBindingConfirmationReflectsSourceAndStoppedVM() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        let store = AccountStore(paths: CCHPaths(root: root))
        let offline = NodeWizard(model: model, kind: .replace(AccountRuntime(config: fixtureAccount(.offline), store: store)), prefill: nil)
        XCTAssertNil(offline.spec.warning)
        offline.phase = .passed
        XCTAssertTrue(offline.spec.warning?.contains("离线") == true)
        XCTAssertTrue(offline.spec.warning?.contains("无法改回") == true)
        let host = NodeWizard(model: model, kind: .replace(AccountRuntime(config: fixtureAccount(.hostDirect), store: store)), prefill: nil)
        XCTAssertNil(host.spec.warning)
        host.phase = .passed
        XCTAssertTrue(host.spec.warning?.contains("无法改回本机网络") == true)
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
        XCTAssertEqual(fresh.newAccountHelp, "准备未完成")
        XCTAssertEqual(ready.newAccountHelp, "新建环境（⌘N）")
        XCTAssertEqual(fresh.restoreBackupHelp, "准备未完成")
        XCTAssertEqual(ready.restoreBackupHelp, "从备份恢复环境（⇧⌘R）")
    }

    /// Issue #234: each welcome button's accessibility help names its own action and shortcut.
    func testWelcomeButtonsHelpNamesTheirOwnAction() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        // SwiftUI builds its accessibility tree only once an assistive client asks for one.
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApp.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApp.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
        let view = host(WelcomeView(), model: model)
        let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 720, height: 640),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        view.frame = CGRect(x: 0, y: 0, width: 720, height: 640)
        settle(view, seconds: 0.3)

        var helps: [String: String] = [:]
        func visit(_ node: AnyObject, depth: Int) {
            guard depth < 40 else { return }
            if node.accessibilityRole?() == .button, let label = node.accessibilityLabel?() ?? node.accessibilityTitle?() {
                helps[label] = node.accessibilityHelp?() ?? ""
            }
            for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject, depth: depth + 1) }
        }
        visit(view, depth: 0)
        XCTAssertEqual(helps[OnboardingSpec.restoreTitle], "从备份恢复环境（⇧⌘R）")
        XCTAssertEqual(helps[OnboardingSpec.newAccountTitle], "新建环境（⌘N）")

        // Each button opens the page its help names; ⌘N alone stays bound to 新建账号.
        model.restoreBackup()
        guard case .accountEntry(.restore, _)? = model.sheet else { return XCTFail("恢复 must open the restore page") }
        model.sheet = nil
        model.newAccount()
        guard case .accountEntry(.new, _)? = model.sheet else { return XCTFail("⌘N must open the new-account page") }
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
        let standard = AppModel.workspaceTabs(hasInstalledApplication: false)
        let installed = AppModel.workspaceTabs(hasInstalledApplication: true)
        XCTAssertEqual(standard.map(\.shortcutLabel), ["⌘1", "⌘2", "⌘3"])
        XCTAssertEqual(installed.map(\.shortcutLabel), ["⌘1", "⌘2", "⌘3", "⌘4"])
        XCTAssertEqual(installed.map(\.title), ["概览", "浏览器", "终端", "应用"])
        XCTAssertFalse(GuestDisplayView.isHostShortcut(key: "4", modifiers: [.command], tabs: standard))
        XCTAssertTrue(GuestDisplayView.isHostShortcut(key: "4", modifiers: [.command], tabs: installed))
        XCTAssertFalse(GuestDisplayView.isHostShortcut(key: "4", modifiers: [.command, .option], tabs: installed))
        XCTAssertEqual(AppModel.visibleTab(.application, lifecycleRefusal: nil, tabs: installed), .application)
        XCTAssertEqual(AppModel.visibleTab(.application, lifecycleRefusal: nil, tabs: standard), .overview)
        XCTAssertEqual(AppModel.visibleTab(.application, lifecycleRefusal: "正在重置…", tabs: installed), .overview)
        XCTAssertTrue(AppModel.canSelectTab(.overview, hasAccount: true, lifecycleRefusal: "正在重置环境…", sheetOpen: false))
        XCTAssertFalse(AppModel.canSelectTab(.browser, hasAccount: true, lifecycleRefusal: "正在重置环境…", sheetOpen: false))
        XCTAssertFalse(AppModel.canSelectTab(.terminal, hasAccount: false, lifecycleRefusal: nil, sheetOpen: false))
        XCTAssertFalse(AppModel.canSelectTab(.overview, hasAccount: true, lifecycleRefusal: nil, sheetOpen: true))
        XCTAssertTrue(AppModel.canSelectTab(.terminal, hasAccount: true, lifecycleRefusal: nil, sheetOpen: false))
        // 视图 menu checkmark and the segmented control follow the tab on screen, not the remembered one.
        XCTAssertEqual(AppModel.visibleTab(.terminal, lifecycleRefusal: "正在重置环境…"), .overview)
        XCTAssertEqual(AppModel.visibleTab(.terminal, lifecycleRefusal: nil), .terminal)
        XCTAssertNil(PowerControlSpec(vmState: .running, lifecycleRefusal: nil).toggleRefusal)
        XCTAssertEqual(PowerControlSpec(vmState: .stopping, lifecycleRefusal: nil).toggleRefusal, "正在关机…")
        XCTAssertEqual(PowerControlSpec(vmState: .stopped, lifecycleRefusal: "cchouse 正在退出").toggleRefusal, "cchouse 正在退出")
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
        let contentSource = src.replacingOccurrences(of: ".cc(.footnote", with: ".cc(")
        for gone in ["关闭此窗口", "断点继续", "不会改动现有数据", "SetupSteps", "NoteBox", "spec.intro", "footnote",
                     "高级选项", "恢复官方地址", "导入本地运行环境", "开始下载", "稍后在偏好设置中下载",
                     "SHA-256（可选）", "恢复默认", "NodeField("] {
            XCTAssertFalse(contentSource.contains(gone), gone)
        }
        for removed in ["其他来源", "从文件导入…", "需要更新运行环境", "house.fill"] {
            XCTAssertFalse(src.contains(removed), removed)
        }
        XCTAssertTrue(src.contains("applicationIconImage"))
        XCTAssertTrue(src.contains("清除未完成的下载"))
    }

    /// Issue #273: the setup page re-evaluates `body` on every progress tick; the 1.7 MB AppIcon.icns is read once.
    func testAppBrandIconIsResolvedOnce() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        let before = AppBrandIcon.image
        var reads = 0
        try AppBrandIcon.withLoaderForTesting({ reads += 1; return NSImage(contentsOf: Self.repoAppIcon) }) {
            let first = try XCTUnwrap(AppBrandIcon.image)
            for _ in 0..<5 { XCTAssertTrue(AppBrandIcon.image === first) }
            let h = host(setupView(model, freshDownloading), model: model)
            h.rootView = AnyView(setupView(model, freshInstalling).environmentObject(model))
            settle(h)
        }
        XCTAssertEqual(reads, 1, "progress updates reuse the cached icon")

        var missing = 0
        AppBrandIcon.withLoaderForTesting({ missing += 1; return nil }) {
            XCTAssertNil(AppBrandIcon.image)
            XCTAssertNil(AppBrandIcon.image)
        }
        XCTAssertEqual(missing, 1, "a missing icon is remembered too")

        struct Thrown: Error {}
        XCTAssertThrowsError(try AppBrandIcon.withLoaderForTesting({ missing += 1; return nil }) {
            _ = AppBrandIcon.image
            throw Thrown()
        })
        XCTAssertTrue(AppBrandIcon.image === before, "the test loader and its cache never outlive the scope")
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(missing, 2)
    }

    /// Issue #273: the page header draws the shipped AppIcon.icns (the warm honeycomb, not the generic blue app icon)
    /// inside a fixed 30 × 30 slot, and a missing icon leaves the slot empty instead of pulling the title left.
    func testSetupHeaderRendersRepoAppIconInFixedSlot() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        let icon = try XCTUnwrap(NSImage(contentsOf: Self.repoAppIcon))
        let blank = NSImage(size: icon.size, flipped: false) { _ in true }
        let drawn = try rgba(setupPage(model, freshDownloading, icon: icon))
        let emptyRep = try setupPage(model, freshDownloading, icon: blank)
        let empty = try rgba(emptyRep)
        XCTAssertEqual(try rgba(setupPage(model, freshDownloading, icon: nil)), empty,
                       "no icon keeps the 30 × 30 slot: the title does not move")

        let width = emptyRep.pixelsWide
        let scale = CGFloat(width) / Self.pageCanvas.width
        var minX = Int.max, maxX = -1, minY = Int.max, maxY = -1, warm = 0, cool = 0
        for pixel in stride(from: 0, to: empty.count, by: 4) where drawn[pixel..<pixel + 4] != empty[pixel..<pixel + 4] {
            let x = (pixel / 4) % width, y = (pixel / 4) / width
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            let r = Int(drawn[pixel]), g = Int(drawn[pixel + 1]), b = Int(drawn[pixel + 2])
            if r > b + 40, r >= g { warm += 1 } else if b > r + 20 { cool += 1 }
        }
        XCTAssertGreaterThanOrEqual(maxX, 0, "the icon draws something")
        let slot = 30 * scale + 1
        XCTAssertLessThanOrEqual(CGFloat(maxX - minX + 1), slot, "icon stays inside its 30 × 30 slot")
        XCTAssertLessThanOrEqual(CGFloat(maxY - minY + 1), slot, "icon stays inside its 30 × 30 slot")
        XCTAssertGreaterThan(CGFloat(maxX - minX + 1), 20 * scale, "icon fills its slot")
        XCTAssertGreaterThan(warm, cool * 4, "AppIcon.icns is the orange-earth honeycomb, not a generic blue icon")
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
        XCTAssertTrue(sheet.contains("wizard.spec.exitRisks"), "the passed-state exit risk advisories come from NodeSheetSpec")
        XCTAssertTrue(sheet.contains("wizard.spec.exitIPVerification"), "swap-relay exit IP verification comes from NodeSheetSpec")
        XCTAssertEqual(NodeCheckStep.allCases.map(\.title), ["连接网络", "固定 IP", "网址解析"])
    }

    func testSourceLintGetNodeLinkRestraint() throws {
        let nodeSheet = try source("UI/NodeSheet.swift")
        XCTAssertTrue(nodeSheet.contains("wizard.spec.getNodeLinkTitle"))
        XCTAssertTrue(nodeSheet.contains(".buttonStyle(.ccLink)"))
        XCTAssertTrue(nodeSheet.contains("NSWorkspace.shared.open(NodeSheetSpec.networkGuideURL)"))
        for file in ["UI/RootView.swift", "UI/Tabs.swift", "UI/AccountEntrySheet.swift",
                     "UI/PreferencesSheet.swift", "UI/BackupSheets.swift", "UI/OnboardingGuide.swift"] {
            let text = try source(file)
            XCTAssertFalse(text.contains("了解独立网络"), "\(file) must not surface cloud entry")
            XCTAssertFalse(text.contains("获取独享节点"), "\(file) must not surface cloud entry")
            XCTAssertFalse(text.contains("networkGuideURL"), "\(file) must not reference networkGuideURL")
        }
    }

    func testNodeWizardGetNodeLinkReactsToExitTextAndMode() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }

        let newWizard = NodeWizard(model: model, kind: .new, prefill: nil)
        XCTAssertEqual(newWizard.netMode, .fixedNode)
        XCTAssertEqual(newWizard.spec.getNodeLinkTitle, "了解独立网络")
        newWizard.exit = "  \t\n "
        XCTAssertEqual(newWizard.spec.getNodeLinkTitle, "了解独立网络")
        newWizard.exit = "socks5://192.0.2.10:1080"
        XCTAssertNil(newWizard.spec.getNodeLinkTitle)
        newWizard.exit = ""
        XCTAssertEqual(newWizard.spec.getNodeLinkTitle, "了解独立网络")
        for mode in [NetworkMode.hostDirect, .offline] {
            newWizard.netMode = mode
            XCTAssertNil(newWizard.spec.getNodeLinkTitle)
        }
        newWizard.netMode = .fixedNode
        XCTAssertEqual(newWizard.spec.getNodeLinkTitle, "了解独立网络")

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
            XCTAssertEqual(wizard.spec.getNodeLinkTitle, "了解独立网络")
            wizard.exit = " \n "
            XCTAssertEqual(wizard.spec.getNodeLinkTitle, "了解独立网络")
            wizard.exit = "vless://uuid@example.com:443"
            XCTAssertNil(wizard.spec.getNodeLinkTitle)
            wizard.exit = ""
            for phase in [NodeWizard.Phase.checking, .passed, .failed("失败")] {
                wizard.phase = phase
                XCTAssertNil(wizard.spec.getNodeLinkTitle)
            }
        }
    }

    func testOverviewExposesFolderAndExtensionActions() throws {
        let tabs = try source("UI/Tabs.swift")
        let card = try source("UI/ExtensionsCard.swift")
        let workspace = try source("UI/DesktopAppWorkspace.swift")
        XCTAssertTrue(workspace.contains("StoppedPage.title : DesktopAppUX.shortName"))
        XCTAssertTrue(tabs.contains("文件夹访问"))
        XCTAssertTrue(tabs.contains("移除授权"))
        XCTAssertTrue(tabs.contains("在终端打开"))
        XCTAssertTrue(tabs.contains("沿用 Mac 路径"))
        XCTAssertTrue(card.contains("slider.horizontal.3"))
        XCTAssertFalse(card.contains(#"CCActionMenu("操作""#))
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
        XCTAssertEqual(AppModel.folderChooserAccessMessage, "环境可读写所选文件夹。")
        XCTAssertFalse(model.contains("case addFolder("))
        let start = try XCTUnwrap(model.range(of: "func confirmFolder("))
        let end = try XCTUnwrap(model[start.upperBound...].range(of: "\n    }"))
        let confirm = String(model[start.lowerBound..<end.upperBound])
        XCTAssertTrue(confirm.contains(".folderWarning("), confirm)
        XCTAssertEqual(FolderPolicy.shareName(for: "/Users/x/proj", existing: ["proj"]), "proj-2", "aliases never clash")
    }

    /// Alerts: one consequence each; the data-loss and safety sentences stay.
    func testAlertsKeepOnlyTheConsequence() {
        XCTAssertTrue(DialogsModifier.resetMessage.contains("清空环境内文件和登录状态"))
        XCTAssertTrue(DialogsModifier.deleteMessage.contains("不可恢复"))
        XCTAssertTrue(FolderPolicy.Warning.homeDirectory.message.contains("家目录"))
        XCTAssertTrue(FolderPolicy.Warning.sensitive("~/.ssh").message.contains("密钥"))
        XCTAssertLessThanOrEqual(DialogsModifier.activeTerminalMessage.count, 24)
        for message in [DialogsModifier.resetMessage, DialogsModifier.deleteMessage] {
            XCTAssertTrue(message.hasSuffix(DesktopAppUX.backupExclusions))
            XCTAssertLessThanOrEqual(message.count, 80, message)
        }
    }

    func testIMEBarSendFailureShowsAnErrorDialog() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }
        model.tab = .browser
        model.imeVisible = true
        model.sendIME("输入示例")

        guard case .error(let message)? = model.dialog else { return XCTFail("Expected a persistent input error") }
        XCTAssertEqual(message, "输入失败：环境尚未就绪")
        XCTAssertFalse(model.imeVisible)
        XCTAssertNil(model.toast)
    }

    func testPowerActionsWaitForConfirmationWithAnActiveTerminal() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.offline))
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        let attempt = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        rt.externalSessionOpened()

        model.powerToggle(rt)
        guard case .activeTerminal(let target, .shutdown, attempt)? = model.dialog else {
            return XCTFail("Expected shutdown confirmation")
        }
        XCTAssertTrue(target === rt)
        XCTAssertEqual(rt.vmState, .running)
        model.dialog = nil
        model.restart(rt)
        guard case .activeTerminal(let restartTarget, .restart, attempt)? = model.dialog else {
            return XCTFail("Expected restart confirmation")
        }
        XCTAssertTrue(restartTarget === rt)
        XCTAssertEqual(rt.vmState, .running)
        XCTAssertNil(rt.operation)
        rt.teardown(error: nil)
    }

    func testGatewayRestartHintPersistsForTheFailedVMOnly() throws {
        var account = fixtureAccount(.fixedNode)
        account.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                              keychainRef: AccountConfig.keychainRef(for: account.id))
        let (model, root) = try makeModel(readyBase: true, account: account)
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        rt.recordGatewayFlushFailure(for: attempt)
        XCTAssertTrue(model.gatewayRestartRequired.contains(rt.id))
        rt.lastError = "无法保存剪贴板设置"
        XCTAssertTrue(model.gatewayRestartRequired.contains(rt.id))
        rt.teardown(error: nil)
        XCTAssertFalse(model.gatewayRestartRequired.contains(rt.id))
    }

    func testMainAccountMenuUsesTheSelectedAccountsActionGates() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.offline))
        defer { dispose(model, root) }
        let delegate = AppDelegate(model: model, exportDiagnosticsAction: { _ in })
        let rt = try XCTUnwrap(model.selected)
        let power = NSMenuItem(title: "", action: NSSelectorFromString("accountPower"), keyEquivalent: "")
        XCTAssertTrue(delegate.validateMenuItem(power))
        XCTAssertEqual(power.title, "启动")

        let spec = model.moreMenuSpec(for: rt)
        for action in MoreMenuSpec.mainMenuActions {
            let expected = try XCTUnwrap(spec.items.first { $0.action == action })
            let item = NSMenuItem(title: "", action: NSSelectorFromString("performAccountAction:"), keyEquivalent: "")
            item.representedObject = action.rawValue
            XCTAssertEqual(delegate.validateMenuItem(item), expected.isEnabled)
            XCTAssertEqual(item.title, expected.title)
            XCTAssertEqual(item.toolTip, expected.disabledReason)
            model.sheet = .preferences
            XCTAssertFalse(delegate.validateMenuItem(item))
            XCTAssertFalse(delegate.validateMenuItem(power))
            model.sheet = nil
        }
    }

    /// The workspace shows at most one banner: 未响应 > 唤醒核对 > 首连中 > 断开 > 错误 > Mac 空间不足 > 系统组件.
    func testOneBannerAtATime() {
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: true, wakeVerifying: true, connecting: true,
                                           error: "x",
                                           startupError: "未响应", baseNeedsSetup: true), .startupError("未响应"))
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: true, wakeVerifying: true, connecting: true,
                                           error: "x", baseNeedsSetup: true),
                       .wakeVerifying)
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: true, wakeVerifying: false, connecting: true,
                                           error: "x", baseNeedsSetup: true),
                       .connecting)
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: true, error: "x", baseNeedsSetup: true), .disconnect)
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: false, error: "x", baseNeedsSetup: true), .error("x"))
        XCTAssertEqual(WorkspaceBanner.pick(disconnected: false, error: nil, baseNeedsSetup: true), .baseSetup)
        XCTAssertNil(WorkspaceBanner.pick(disconnected: false, error: nil))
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
        for (name, facts) in [("checking", freshChecking), ("fresh", freshDownloading), ("paused", freshPaused), ("installing", freshInstalling), ("pausing", freshPausing), ("failed", freshFailed)] {
            let size = fitting(setupView(model, facts), model: model)
            XCTAssertGreaterThan(size.height, 160, "\(name): icon, title and progress / form")
            XCTAssertLessThanOrEqual(size.height, Self.pageCanvas.height, "\(name): \(size.height)pt")
            XCTAssertLessThanOrEqual(size.width, Self.pageCanvas.width, "\(name): \(size.width)pt")
        }
        XCTAssertEqual(fitting(setupView(model, freshChecking), model: model).height,
                       fitting(setupView(model, freshDownloading), model: model).height, accuracy: 0.5,
                       "the card must not jump when the numbers appear")
        // Progress text keeps one line while downloading. A source switch may wrap to a second line, on macOS 15 even
        // without another fast download, and so may the install: it is never truncated and still fits the 940×600 minimum window.
        func progress(_ rate: String) -> String { "已准备 1031 / 1031 MB（实际下载通常更少） · 下载速度 \(rate) MB/s" }
        for inSheet in [false, true] {
            func height(_ title: String, _ detail: String) -> CGFloat {
                fitting(setupView(model, .init(state: .working(title: title, detail: detail, fraction: 0.5)), inSheet: inSheet),
                        model: model).height
            }
            let short = height("正在下载…", "0 MB")
            XCTAssertEqual(height("正在下载…", progress("123.4")), short, accuracy: 0.5, "inSheet: \(inSheet)")
            XCTAssertLessThanOrEqual(height("正在切换下载源…", progress("0.0")), short + 16, "at most one more line, inSheet: \(inSheet)")
            let wrapped = height("正在安装…", "正在切换下载源… · \(progress("123.4"))")
            XCTAssertGreaterThan(wrapped, short, "wraps instead of truncating")
            XCTAssertLessThanOrEqual(wrapped, 548, "940×600 minus the 52pt toolbar")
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
        for (name, facts) in [("checking", freshChecking), ("fresh", freshDownloading), ("paused", freshPaused), ("installing", freshInstalling), ("pausing", freshPausing), ("failed", freshFailed)] {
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
            XCTAssertEqual(wizard.title, "绑定独立网络")
            XCTAssertNil(wizard.spec.warning)
            wizard.phase = .passed
            XCTAssertEqual(wizard.spec.warning, "以后仅经此网络上网，无法改回离线或本机网络。")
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
                throw NodeProbeRunner.Failure(step: .connectivity, label: "网络用户名或密码错误", message: "fixture")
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
            XCTAssertEqual(flow.spec.primaryTitle, passes ? "打开" : "绑定网络")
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
            ("ExtensionsSheet", AnyView(ExtensionsSheet(catalog: model.extensionsCatalog, preview: Self.extensionsSheetFixture))),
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

    private static func makeSnapshotBitmapRep(for bounds: CGRect, scale: CGFloat = 2) throws -> NSBitmapImageRep {
        let width = max(1, Int((bounds.width * scale).rounded(.up)))
        let height = max(1, Int((bounds.height * scale).rounded(.up)))
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = bounds.size
        return rep
    }

    private func renderBitmap(_ host: NSView, dark: Bool = false) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            host.cacheDisplay(in: host.bounds, to: rep)
        }
        return rep
    }

    private func renderFreshBitmap<V: View>(_ view: V, model: AppModel, size: CGSize? = nil, dark: Bool = false) throws -> NSBitmapImageRep {
        let h = host(view, model: model, dark: dark)
        let resolved = size ?? h.fittingSize
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10_000, y: -10_000), size: resolved),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = h
        defer { window.contentView = nil; window.close() }
        h.frame = CGRect(origin: .zero, size: resolved)
        h.layoutSubtreeIfNeeded()
        settle(h, seconds: 0.25)
        return try renderBitmap(h, dark: dark)
    }

    private func compareMountedSteps(_ name: String, host: NSView, baseline: NSBitmapImageRep) throws {
        let expected = try rgba(baseline)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while true {
            // SwiftUI can start a row transition on the first update after a slow layout.
            // Advance both the run loop and layout until the exact final frame is visible.
            settle(host, seconds: 0.1)
            let rendered = try renderBitmap(host)
            if baseline.pixelsWide == rendered.pixelsWide, baseline.pixelsHigh == rendered.pixelsHigh,
               try rgba(rendered) == expected { return }
            if ContinuousClock.now >= deadline {
                let png = try XCTUnwrap(rendered.representation(using: .png, properties: [:]))
                try compareShot(name, baseline: baseline, renderedPNG: png)
                return
            }
        }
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
            try compareMountedSteps("issue-202-account-entry-passed", host: view, baseline: expectedRep)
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
            try compareMountedSteps("node-sheet-\(stage)-failed", host: view, baseline: expectedRep)
        }
    }

    // MARK: source lint (docs/ux/README.md §5–§6, §9)

    private func uiSources(subdirectory: String = "") throws -> [(name: String, text: String)] {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/UI")
            .appendingPathComponent(subdirectory).standardizedFileURL
        return try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }.sorted()
            .map { ($0, try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) }
    }

    func testSourceLintDesignTokens() throws {
        let rules = [
            (#"\.system\s*\(\s*size\s*:\s*\d"#, "Use Font.cc with CCType or CCIcon"),
            (#"cornerRadius\s*:\s*\d"#, "Use Radius"),
            (#"\bstrokeBorder\s*\("#, "Use hairlineBorder"),
            (#"\bColor\s*\(\s*(hex|red)\s*:"#, "Use Palette"),
            (#"\bColor\.dynamic\s*\("#, "Use Palette"),
        ]
        let checks = try rules.map { (try NSRegularExpression(pattern: $0.0), $0.1) }
        for (name, text) in try uiSources() where name != "Theme.swift" {
            for (pattern, guidance) in checks {
                let range = NSRange(text.startIndex..., in: text)
                for match in pattern.matches(in: text, range: range) {
                    let line = (text as NSString).substring(to: match.range.location)
                        .reduce(1) { $1.isNewline ? $0 + 1 : $0 }
                    XCTFail("\(name):\(line): \(guidance)")
                }
            }
        }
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
        let plainAllowed: Set = ["SidebarRow", "ToastView", "CCSegmented",
                                 "FolderRow", "TerminalDirectoryMenu", "TerminalDirRow", "WorkspacePowerSwitch"]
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

    /// §5: a sheet's body and footer share one `.ccPrimary`; row actions in 偏好设置 are `.cc`.
    func testSourceLintPreferencesSinglePrimary() throws {
        let preferences = try source("UI/PreferencesSheet.swift")
        XCTAssertEqual(preferences.components(separatedBy: ".ccPrimary").count - 1, 1, "偏好设置 keeps only 完成 as .ccPrimary")
        let theme = try source("UI/Theme.swift")
        XCTAssertTrue(theme.contains("static var ccLinkQuiet: CCLinkButtonStyle"), "neutral inline link for quiet actions")
    }

    /// Offscreen `cacheDisplay` drew a `strokeBorder` capsule's bounding-box edges as vertical lines beside
    /// the curve. The column at the capsule's left and right extremes stays background where the curve
    /// has turned inward: always for an explicit `hairlineBorder(Capsule())`, and for `.cc` on macOS 26+,
    /// where it is a capsule. Older systems draw `.cc` as a rounded rectangle with straight sides, so there
    /// the column just outside it stays background.
    func testCapsuleEdgesLeaveNoOffscreenLines() throws {
        let capsule = Capsule().fill(Palette.cardSurface).hairlineBorder(Capsule(), Palette.hairline2)
            .frame(width: 80, height: 26)
        try assertEdgeColumns(capsule, name: "hairlineBorder(Capsule())", outside: 0)
        if #available(macOS 26.0, *) {
            try assertEdgeColumns(Button("恢复备份") {}.buttonStyle(.cc), name: ".cc", outside: 0)
        } else {
            try assertEdgeColumns(Button("恢复备份") {}.buttonStyle(.cc), name: ".cc", outside: 1)
        }
    }

    /// Renders `view` padded on white, at the window's scale and at 1x (non-Retina runners), and checks the
    /// columns `outside` pixels beyond its left and right edges are background on the rows where a capsule's
    /// arc has turned at least 2px inward: clear of the arc's own antialiasing, inside the band the stray
    /// `strokeBorder` line covered.
    private func assertEdgeColumns<V: View>(_ view: V, name: String, outside: Int) throws {
        _ = NSApplication.shared
        let pad: CGFloat = 20
        let host = NSHostingView(rootView: view.padding(pad).background(Color.white).environment(\.colorScheme, .light))
        host.appearance = NSAppearance(named: .aqua)
        let size = host.fittingSize
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.frame = CGRect(origin: .zero, size: size)
        settle(host, seconds: 0.2)
        let oneX = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width.rounded(.up)),
                                                  pixelsHigh: Int(size.height.rounded(.up)), bitsPerSample: 8,
                                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        oneX.size = host.bounds.size
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: oneX) }
        for rep in [try renderBitmap(host), oneX] {
            let scale = CGFloat(rep.pixelsWide) / size.width
            let left = Int((pad * scale).rounded()) - outside
            let right = Int(((size.width - pad) * scale).rounded()) - 1 + outside
            let radius = (size.height - 2 * pad) * scale / 2
            let center = pad * scale + radius
            let rise = (radius * radius - (radius - 2) * (radius - 2)).squareRoot().rounded(.up)
            func gray(_ x: Int, _ y: Int) throws -> CGFloat {
                let c = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                return (c.redComponent + c.greenComponent + c.blueComponent) / 3
            }
            let background = try gray(2, 2)
            for y in [Int((center - rise).rounded()), Int((center + rise).rounded())] {
                for x in [left, right] {
                    XCTAssertEqual(try gray(x, y), background, accuracy: 1.5 / 255,
                                   "\(name) @\(scale)x: edge column x=\(x) y=\(y) is not background")
                }
            }
        }
    }

    func testSettingsGroupTerminalAndAppUpdatesIndependently() throws {
        let source = try source("UI/PreferencesSheet.swift")
        XCTAssertTrue(source.contains(#"CCSheet("设置","#))
        let start = try XCTUnwrap(source.range(of: "sectionTitle(\"终端\")"))
        let end = try XCTUnwrap(source.range(of: "sectionTitle(\"应用更新\")"))
        XCTAssertLessThan(start.lowerBound, end.lowerBound)
        let terminal = source[start.upperBound..<end.lowerBound]
        XCTAssertTrue(terminal.contains("claudeRow"))
        XCTAssertTrue(terminal.contains("cliRow"))
        XCTAssertFalse(terminal.contains("updateRow"))
        XCTAssertTrue(source[end.upperBound...].contains("CCGroupBox { updateRow }"))
    }

    /// 偏好设置 in its tallest states still fits the sheet limit.
    func testPreferencesFitSheetLimit() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(), runtimeUpdate: true)
        defer { dispose(model, root) }
        let states: [(String, CLIInstaller.Status, AppUpdatePresentation?)] = [
            ("cli-hint", .installed(CLIInstaller.userLink), .availableDefault),
            ("not-installed", .notInstalled, .availableDefault),
            ("reminder", .stale(CLIInstaller.userLink),
             AppUpdatePresentation(availability: .available, canCheckForUpdates: true,
                                   automaticallyChecksForUpdates: true, automaticallyDownloadsUpdates: true,
                                   pendingReminderVersion: "0.1.32")),
            ("download-failure", .installed(CLIInstaller.userLink),
             AppUpdatePresentation(availability: .available, canCheckForUpdates: true,
                                   automaticallyChecksForUpdates: true, automaticallyDownloadsUpdates: false,
                                   lastDownloadFailure: AppUpdateDownloadFailure(version: "0.1.33", reason: "网络连接中断"))),
            ("dev-unavailable", .notInstalled,
             AppUpdatePresentation(availability: .unavailable(.devBuild), canCheckForUpdates: false,
                                   automaticallyChecksForUpdates: false, automaticallyDownloadsUpdates: false)),
        ]
        for (name, cli, update) in states {
            let sheet = PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache, previewUpdate: update,
                                         previewCLIStatus: cli, previewUsage: Self.usageFixture)
            let size = fitting(sheet, model: model)
            XCTAssertEqual(size.width, 456, accuracy: 0.5, name)
            XCTAssertLessThanOrEqual(size.height, Self.sheetLimit, "\(name): \(size.height)pt")
        }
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
        XCTAssertEqual(Set(sheets), ["NodeSheet", "ExportBackupSheet", "AccountEntrySheet", "PreferencesSheet", "GuideSheet",
                                     "ExtensionsSheet", "HostConnectConfirmationSheet", "RenameAccountSheet"])
        let setup = try source("UI/BaseSetupView.swift")
        XCTAssertTrue(setup.contains("CCSheet(title"), "the 运行环境 sheet shares the shell")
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
        XCTAssertTrue(chrome.contains(".help(\"关闭\")") && chrome.contains(".accessibilityLabel(\"关闭\")"))
        XCTAssertTrue(chrome.contains("secondary?.cancels == true"), "only the footer cancel action owns Esc")
        for file in ["UI/NodeSheet.swift", "UI/AccountEntrySheet.swift", "UI/BackupSheets.swift", "UI/BaseSetupView.swift",
                     "UI/RenameAccountSheet.swift"] {
            let text = try source(file)
            XCTAssertTrue(text.contains("closeBindsEscape: !footer.bindsEscape"), "\(file): × must yield Esc to 取消")
        }
    }

    /// 扩展管理… entry points (docs/ux/README.md §11.1): below 设置… in the cchouse and status menus without a
    /// shortcut, gated only by another open sheet; 偏好设置 itself gains no extension page.
    func testSourceLintExtensionsEntries() throws {
        let appDelegate = try source("AppDelegate.swift")
        let lines = appDelegate.components(separatedBy: "\n")
        let entries = lines.indices.filter { lines[$0].contains("withTitle: ExtensionsEntrySpec.title, action: #selector(extensions)") }
        XCTAssertEqual(entries.count, 2, "cchouse menu and status menu")
        for index in entries {
            XCTAssertTrue(lines[index].contains("keyEquivalent: \"\""), "扩展管理… has no shortcut")
            XCTAssertTrue(lines[index - 1].contains("\"设置…\""), "扩展管理… sits right below 设置…")
        }
        XCTAssertTrue(appDelegate.contains("return model?.canPresentGlobalSheet == true"))
        let menu = try source("UI/EnvironmentMenu.swift")
        let accountMenu = try source("UI/Specs/AccountMenuSpec.swift")
        XCTAssertTrue(accountMenu.contains("case .extensions: presentGlobalSheet(.extensions)"))
        XCTAssertTrue(accountMenu.contains("case .preferences: presentGlobalSheet(.preferences)"))
        XCTAssertTrue(appDelegate.contains("if item.action == #selector(preferences) || item.action == #selector(extensions)"))
        XCTAssertTrue(menu.contains("item.action == .copyCommand ? current.id.cliAttachCommand"))
        XCTAssertEqual(ExtensionsEntrySpec.title, "扩展管理…")
        let preferences = try source("UI/PreferencesSheet.swift")
        XCTAssertFalse(preferences.contains("扩展"), "偏好设置 stays free of extension management")
        XCTAssertFalse(preferences.contains("Extensions"))
        XCTAssertFalse(preferences.contains("剪贴板"), "偏好设置 stays free of a global clipboard switch")
        XCTAssertFalse(preferences.contains("clipboardSync"))
        let sheet = try source("UI/ExtensionsSheet.swift")
        XCTAssertEqual(sheet.components(separatedBy: "catalog.update(").count - 1, 1,
                       "Even stopped services must go through the shared update confirmation")
        XCTAssertTrue(sheet.contains("Button(\"更新\") { catalog.update("))
        XCTAssertFalse(sheet.contains("从文件安装"), "no install-from-file")
        XCTAssertFalse(sheet.contains("NSOpenPanel"))
        XCTAssertFalse(sheet.contains("searchable"), "no search field")
        XCTAssertTrue(sheet.contains("role: .destructive"), "移除 confirms with a native destructive alert")
        XCTAssertTrue(sheet.contains("Button(\"完成\")") && sheet.contains(".keyboardShortcut(.defaultAction)"))
        let card = try source("UI/ExtensionsCard.swift")
        XCTAssertTrue(card.contains("ExtensionsCardSpec.manageTitle"), "Overview card header exposes extension management")
        XCTAssertTrue(card.contains("ExtensionRowMetrics"), "Overview card uses shared ExtensionRowMetrics")
        XCTAssertFalse(card.contains("wrapWidth"), "480pt wrap jump is removed")
        XCTAssertTrue(card.contains("BackupPassphraseClipboard.copy(address"), "the address is copied through the private-marker path")
        XCTAssertTrue(card.contains("rt.plugins.copyToken(for: entry)"), "the token is copied through the private-marker path")
        XCTAssertFalse(card.contains("Text(address)") || card.contains("tokenMask"), "the row never displays connection values")
        XCTAssertTrue(card.contains(".menuStyle(.borderlessButton)") && card.contains("Image(systemName: \"ellipsis\")"))
        XCTAssertTrue(card.contains(".accessibilityLabel(\"更多操作 \\(name)\")"))
        XCTAssertTrue(card.contains(".accessibilityLabel(\"启动 \\(name)\")"))
        XCTAssertTrue(card.contains(".toggleStyle(.checkbox)"))
        XCTAssertFalse(card.contains("已停止使用"), "disconnect feedback should use the same wording for both controls")
        XCTAssertTrue(card.contains(".id(checkboxRevision)"), "a refused checkbox click must reset the native control")
        XCTAssertTrue(card.contains("case .loopbackInUse"))
        XCTAssertTrue(card.contains("model.sheet = .hostConnect"))
        let confirmation = try source("UI/HostConnectConfirmationSheet.swift")
        XCTAssertTrue(confirmation.contains(".keyboardShortcut(.cancelAction)"))
        XCTAssertTrue(confirmation.contains(".keyboardShortcut(.defaultAction)"))
        XCTAssertTrue(confirmation.contains("paused: stationary"))
        XCTAssertFalse(card.contains("Text(\"启动\")") || card.contains("打开配置"))
    }

    func testExtensionsEntryOpensWithoutAccountsAndRespectsModalState() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }
        XCTAssertTrue(model.runtimes.isEmpty)
        XCTAssertTrue(model.canOpenExtensions)
        model.sheet = .preferences
        XCTAssertFalse(model.presentGlobalSheet(.extensions))
        XCTAssertEqual(model.sheet?.id, AppModel.Sheet.preferences.id)
        model.sheet = nil
        model.dialog = .error("示例错误")
        XCTAssertFalse(model.presentGlobalSheet(.extensions))
        XCTAssertNil(model.sheet)
        model.dialog = nil
        XCTAssertTrue(model.presentGlobalSheet(.extensions))
        XCTAssertEqual(model.sheet?.id, AppModel.Sheet.extensions.id)
        XCTAssertFalse(model.canOpenExtensions)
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
        let presentationSources = try uiSources() + uiSources(subdirectory: "Specs") + ["AppModel.swift", "AppDelegate.swift", "AccountTxn.swift"].map {
            (name: $0, text: try source($0))
        }
        let obsolete = ["原共有", "停止所有账号", "关闭账号环境", "共享文件夹", "固定节点", "fixed_node", "未联网"]
        // Shared errors and core/nethelper copy can reach both the UI and cch.
        let coreDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHCore").standardizedFileURL
        let kitDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit").standardizedFileURL
        let coreSources = try FileManager.default.subpathsOfDirectory(atPath: coreDir.path)
            .filter { $0.hasSuffix(".swift") }
            .map { (name: "CCHCore/\($0)", text: try String(contentsOf: coreDir.appendingPathComponent($0), encoding: .utf8)) }
        let kitSources = try FileManager.default.subpathsOfDirectory(atPath: kitDir.path)
            .filter { $0.hasSuffix(".swift") }
            .map { (name: "CCHouseKit/\($0)", text: try String(contentsOf: kitDir.appendingPathComponent($0), encoding: .utf8)) }
        let nethelperLib = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../rust/cch-nethelper/src/lib.rs").standardizedFileURL
        let nethelperRaw = try String(contentsOf: nethelperLib, encoding: .utf8)
        let nethelperProd = nethelperRaw.components(separatedBy: "#[cfg(test)]").first ?? nethelperRaw
        let rustSources = [(name: "rust/cch-nethelper/src/lib.rs", text: nethelperProd)]
        let cli = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../cli/Sources").standardizedFileURL
        let prompts = try FileManager.default.subpathsOfDirectory(atPath: cli.path)
            .filter { $0.hasSuffix(".swift") }
            .map { (name: $0, text: try String(contentsOf: cli.appendingPathComponent($0), encoding: .utf8)) }
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../..").standardizedFileURL
        let docSources = try ["README.md", "README.en.md", "docs/plugins-user-guide.md"].map {
            (name: $0, text: try String(contentsOf: repoRoot.appendingPathComponent($0), encoding: .utf8))
        }
        let oldTerms = ["口令", "绑定代理", "重绑代理", "更换代理", "代理绑定", "切换到代理", "代理已断开",
                        "代理断开", "备份中的代理", "备份代理", "检测代理", "账号代理", "代理尚未连接", "代理已保存",
                        "代理配置无法检测", "保留代理和", "不同代理出口", "原有的代理配置",
                        "独立代理", "Mac 同路径", "拨号 IP",
                        // #462: container -> 环境, base image -> 系统组件 (Claude 账号 / 无云端账号 / 无需注册 cchouse 账号 remain valid)
                        "新建账号", "账号环境", "重启账号", "重置账号", "删除账号", "账号已关机", "账号名称",
                        "默认账号", "恢复账号", "个账号在线", "暂无账号", "导出账号备份", "重命名账号",
                        "账号目录", "账号磁盘", "运行环境", "按次选号", "账号菜单", "此账号", "所有账号",
                        "账号 ID", "账号ID", "账号操作", "账号状态", "账号未响应"]
        let docOnlyOldTerms = ["未联网", "网络出口", "代理链接"]
        for (name, text) in coreSources + kitSources + rustSources + prompts {
            // Include multiline help text, but skip documentation comments.
            for (index, line) in text.components(separatedBy: "\n").enumerated()
                where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                for term in oldTerms where line.contains(term) {
                    XCTFail("\(name):\(index + 1): \(term)")
                }
            }
        }
        for (name, text) in docSources {
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                for term in oldTerms + docOnlyOldTerms where line.contains(term) {
                    XCTFail("\(name):\(index + 1): \(term)")
                }
            }
        }
        XCTAssertTrue(NetworkNotice.reconnecting.subtitle.hasPrefix(AccountPhase.pausedDisconnected.label))
        XCTAssertEqual(StoppedPage.bindTitle, "绑定网络")
        XCTAssertEqual(StoppedPage.pendingTitle, "待绑定网络")
        XCTAssertEqual(RestoreFlow.ProbeState.idle.nodeLine(endpoint: nil), "备份中的网络")
        XCTAssertEqual(RestoreSheetSpec.failedNodeNote, "备份中的网络不可用，恢复后需重新绑定。")
        XCTAssertTrue(ExportSheetSpec.nodeSecretNote.contains("含加密的网络凭据"))
        XCTAssertTrue(try source("UI/BackupSheets.swift").contains(#"badge("需重绑网络""#))
        XCTAssertTrue(try source("UI/NodeSheet.swift").contains(#"CCFormField("网络地址")"#))
        for (name, text) in presentationSources {
            let literals = text.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.hasPrefix("//") }
                .flatMap { $0.split(separator: "\"", omittingEmptySubsequences: false).enumerated() }
                .compactMap { index, part in index.isMultiple(of: 2) ? nil : part }
            for word in obsolete {
                XCTAssertFalse(literals.contains { $0.contains(word) }, "\(name): \(word)")
            }
        }
        XCTAssertTrue(try source("UI/BackupSheets.swift").contains("原项目文件夹："))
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
        var checked = 0
        for (name, text) in try uiSources() {
            let lines = text.components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.contains("Toggle(") {
                let statement = chain(lines, from: i)
                guard statement.contains(".labelsHidden()") else { continue }
                checked += 1
                // A titled Toggle("两跳") still reads its title; an empty or view-built label needs one.
                let titled = line.range(of: #"Toggle\("[^"]+""#, options: .regularExpression) != nil
                XCTAssertTrue(titled || statement.contains(".accessibilityLabel("),
                              "\(name):\(i + 1): labelsHidden() Toggle needs a title or .accessibilityLabel")
            }
        }
        XCTAssertGreaterThan(checked, 0, "the toolbar power switch is checked")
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
        XCTAssertTrue(rootView.contains(".listStyle(.sidebar)"))
        let moreMenuSection = rootView.components(separatedBy: "struct MoreMenu:").last ?? ""
        let triggerSection = moreMenuSection.components(separatedBy: "static func menuSubtitle").first ?? ""
        XCTAssertTrue(triggerSection.contains("Self.scheduleTracking {"))
        XCTAssertTrue(triggerSection.contains("EnvironmentMenu("))
        XCTAssertTrue(triggerSection.contains(".popUp(positioning:"))
        XCTAssertFalse(triggerSection.contains(".popover("), "Use the native menu for mouse and keyboard tracking")
        let nativeMenu = try source("UI/EnvironmentMenu.swift")
        XCTAssertTrue(nativeMenu.contains("NSMenu()"))
        XCTAssertTrue(nativeMenu.contains("MoreMenu.menuSubtitle(for: item"))
        XCTAssertFalse(nativeMenu.contains(".popover("))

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

    func testWorkspaceKeepsLifecycleGuardsWithoutDuplicateToolbar() throws {
        let rootView = try source("UI/RootView.swift")
        let rootBody = rootView.components(separatedBy: "struct SidebarView: View").first ?? ""
        XCTAssertFalse(rootBody.contains(".toolbar { workspaceToolbar }"), "RootView must not host rt-dependent toolbar outside WorkspaceView")
        let workspaceTail = try XCTUnwrap(rootView.components(separatedBy: "struct WorkspaceView: View").dropFirst().first)
        XCTAssertFalse(workspaceTail.contains(".toolbar { workspaceToolbar }"))
        XCTAssertFalse(workspaceTail.contains("WorkspaceTabPicker("))
        XCTAssertTrue(workspaceTail.contains("workspaceBootOverlay(for:"))
        XCTAssertTrue(workspaceTail.contains("WorkspaceBanner.pick("))

        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.offline))
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        XCTAssertEqual(rt.workspaceToolbarStatus, "已关机")
        XCTAssertNil(rt.powerControl.toggleRefusal)

        let permit = try XCTUnwrap(rt.beginOperation(.reset))
        defer { rt.finishOperation(permit) }
        XCTAssertNotNil(rt.powerControl.toggleRefusal)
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

    func testNativeDefaultEnvironmentSelection() throws {
        let preferences = try source("UI/PreferencesSheet.swift")
        let menu = try XCTUnwrap(preferences.components(separatedBy: "CCSettingsRow(title: \"命令行默认环境\"").last?
            .components(separatedBy: ".accessibilityLabel(").first)
        XCTAssertTrue(menu.contains("Toggle(") && menu.contains("model.isDefault(rt)"))
        XCTAssertFalse(menu.contains("systemImage: \"checkmark\""))
        XCTAssertTrue(menu.contains("model.runtime(rt.id) === rt"))
        XCTAssertTrue(menu.contains("try model.setDefaultAccount(rt)"))
        XCTAssertTrue(menu.contains("设为默认环境失败"))
    }

    func testNativeMoreMenuSubtitlesAndDisabledReasons() {
        let stoppedIdle = MoreMenuSpec.derive(power: .init(vmState: .stopped, lifecycleRefusal: nil), operationStatus: nil,
                                              cliInstalled: false,
                                              showsDefaultControls: true, isDefault: false,
                                              baseAvailable: true, baseWorking: false)
        let restartIdle = stoppedIdle.entries.compactMap { entry -> MoreMenuSpec.Item? in
            if case .item(let i) = entry, i.action == .restart { return i }
            return nil
        }.first
        XCTAssertEqual(restartIdle.flatMap(MoreMenu.menuSubtitle(for:)), "已关机")

        let busy = MoreMenuSpec.derive(power: .init(vmState: .stopped, lifecycleRefusal: "正在重置环境…"), operationStatus: "正在重置…",
                                       cliInstalled: false,
                                       showsDefaultControls: true, isDefault: false,
                                       baseAvailable: true, baseWorking: false)
        let deleteItem = busy.entries.compactMap { entry -> MoreMenuSpec.Item? in
            if case .item(let i) = entry, i.action == .delete { return i }
            return nil
        }.first
        XCTAssertEqual(deleteItem.flatMap(MoreMenu.menuSubtitle(for:)), "正在重置环境…")

        let cliReady = MoreMenuSpec.derive(power: .init(vmState: .stopped, lifecycleRefusal: nil), operationStatus: nil,
                                           cliInstalled: true,
                                           showsDefaultControls: false, isDefault: false,
                                           baseAvailable: true, baseWorking: false)
        let copyItem = cliReady.entries.compactMap { entry -> MoreMenuSpec.Item? in
            if case .item(let i) = entry, i.action == .copyCommand { return i }
            return nil
        }.first
        XCTAssertNotNil(copyItem)
        XCTAssertNil(copyItem.flatMap(MoreMenu.menuSubtitle(for:)))
    }

    // MARK: offscreen renders (temporary directory only)

    func testRenderPreferencesUpdateReminder() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        let reminder = AppUpdatePresentation(
            availability: .available,
            canCheckForUpdates: true,
            automaticallyChecksForUpdates: true,
            automaticallyDownloadsUpdates: false,
            pendingReminderVersion: "0.1.32"
        )
        let sheet = PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache,
                                     previewUpdate: reminder,
                                     previewCLIStatus: .notInstalled, previewUsage: Self.usageFixture)
        try shot("preferences-update-reminder", sheet, model: model)
        try shot("preferences-update-reminder-dark", sheet, model: model, dark: true)
    }

    func testEnvironmentMenuTrackingAllowsMainQueueAndMainActor() {
        _ = NSApplication.shared
        @MainActor final class Probe {
            var entered = false
            var queueRan = false
            var actorRan = false
        }
        let probe = Probe()
        let finished = expectation(description: "Menu tracking ended")
        MoreMenu.scheduleTracking {
            probe.entered = true
            DispatchQueue.main.async { probe.queueRan = true }
            Task { @MainActor in probe.actorRan = true }

            // Exercise AppKit's nested tracking mode without opening a window or taking focus.
            let deadline = Date(timeIntervalSinceNow: 0.5)
            let timer = Timer(fire: deadline, interval: 0, repeats: false) { _ in }
            RunLoop.main.add(timer, forMode: .eventTracking)
            defer { timer.invalidate() }
            while !(probe.queueRan && probe.actorRan), Date() < deadline {
                RunLoop.main.run(mode: .eventTracking, before: deadline)
            }
            XCTAssertTrue(probe.queueRan, "Main queue stalled during menu tracking")
            XCTAssertTrue(probe.actorRan, "MainActor stalled during menu tracking")
            finished.fulfill()
        }
        XCTAssertFalse(probe.entered, "Accessibility presses must return before tracking starts")
        wait(for: [finished], timeout: 2)
    }

    func testEnvironmentMenuIgnoresRemovedTarget() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }
        let current = try XCTUnwrap(model.selected)
        var other = fixtureAccount(.hostDirect)
        other.id = AccountID("other")!
        try model.store.save(other)
        let target = model.added(other)
        model.selectedID = current.id
        let controller = EnvironmentMenu(model: model, current: current)
        XCTAssertEqual(controller.menu.items[1].toolTip, other.displayName)
        model.delete(target)
        XCTAssertNil(model.runtime(target.id))
        XCTAssertTrue(model.canPresentGlobalSheet)
        controller.menu.performActionForItem(at: 1)
        XCTAssertEqual(model.selectedID, current.id)
    }

    func testEnvironmentMenuIgnoresStaleStartAfterExternalStart() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.offline))
        defer { dispose(model, root) }
        let current = try XCTUnwrap(model.selected)
        let original = EnvironmentMenu(model: model, current: current)
        XCTAssertEqual(original.menu.items[0].title, "启动")
        XCTAssertTrue(original.menu.items[0].isEnabled)
        let instance = current.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        current.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        defer { current.teardown(error: nil) }
        current.externalSessions = 1
        original.menu.performActionForItem(at: 0)
        XCTAssertNil(model.dialog)
        XCTAssertEqual(current.vmState, .running)

        // A fresh power action would now request shutdown confirmation.
        let reopened = EnvironmentMenu(model: model, current: current)
        reopened.menu.performActionForItem(at: 0)
        guard case .activeTerminal(_, .shutdown, _) = model.dialog else {
            return XCTFail("Expected a shutdown confirmation")
        }
    }

    func testEnvironmentMenuDeleteTitleTracksHighlight() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }
        let controller = EnvironmentMenu(model: model, current: try XCTUnwrap(model.selected))
        let management = try XCTUnwrap(controller.menu.item(withTitle: "管理环境")?.submenu)
        let item = try XCTUnwrap(management.item(withTitle: "删除环境"))
        func checkTitle(_ color: NSColor) {
            let attributes = item.attributedTitle?.attributes(at: 0, effectiveRange: nil)
            XCTAssertEqual(attributes?[.font] as? NSFont, NSFont.menuFont(ofSize: 0))
            XCTAssertEqual(attributes?[.foregroundColor] as? NSColor, color)
        }
        withExtendedLifetime(controller) {
            checkTitle(.systemRed)
            management.delegate?.menu?(management, willHighlight: item)
            checkTitle(.white)
            management.delegate?.menu?(management, willHighlight: management.items.first)
            checkTitle(.systemRed)
            management.delegate?.menu?(management, willHighlight: item)
            management.delegate?.menu?(management, willHighlight: nil)
            checkTitle(.systemRed)
        }
    }

    func testEnvironmentMenuSwitchIsBoundToRuntimeAndPreservesPowerAndDefault() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }
        let current = try XCTUnwrap(model.selected)
        let single = EnvironmentMenu(model: model, current: current)
        XCTAssertEqual(single.menu.items.map { $0.title.components(separatedBy: "（")[0] },
                       ["启动", "重启环境", "管理环境", "", "新建环境", "从备份恢复"])
        XCTAssertFalse(single.menu.items.contains(where: \.isSectionHeader))
        XCTAssertEqual(single.menu.items[1].toolTip, "已关机")
        if #available(macOS 14.4, *) {
            XCTAssertEqual(single.menu.items[1].subtitle, "已关机")
        } else {
            XCTAssertEqual(single.menu.items[1].title, "重启环境（已关机）")
        }

        var other = fixtureAccount(.hostDirect)
        other.id = AccountID("other")!
        other.displayName = "例\t子\n" + String(repeating: "长期维护", count: 9)
        try model.store.save(other)
        let target = model.added(other)
        try model.setDefaultAccount(current)
        model.selectedID = current.id
        let instance = current.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        current.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        defer { current.teardown(error: nil) }

        let controller = EnvironmentMenu(model: model, current: current)
        let menu = controller.menu
        XCTAssertEqual(menu.items.filter(\.isSectionHeader).map(\.title), ["其他环境", "当前环境"])
        XCTAssertEqual(menu.items[2].title, "当前环境")
        let row = menu.items[1]
        XCTAssertEqual(row.toolTip, other.displayName)
        XCTAssertEqual(row.accessibilityLabel(), other.displayName + "，已关机")
        let text = try XCTUnwrap(row.attributedTitle?.string)
        XCTAssertTrue(text.contains("…\t已关机"))
        XCTAssertEqual(text.filter { $0 == "\t" }.count, 2)
        XCTAssertFalse(text.contains("\n"))
        XCTAssertFalse(text.contains("命令行默认"))
        XCTAssertLessThan(menu.size.width, 310)
        model.sheet = .preferences
        menu.performActionForItem(at: 1)
        XCTAssertTrue(model.selected === current)
        model.sheet = nil
        menu.performActionForItem(at: 1)
        XCTAssertTrue(model.selected === target)
        XCTAssertEqual(current.vmState, .running)
        XCTAssertEqual(target.vmState, .stopped)
        XCTAssertEqual(model.defaultID, current.id)
        XCTAssertEqual(model.store.loadState().defaultAccount, current.id)
        let reopened = EnvironmentMenu(model: model, current: target)
        XCTAssertEqual(reopened.menu.items[1].toolTip, current.config.displayName)
        XCTAssertEqual(reopened.menu.items[3].title, "启动")
        menu.performActionForItem(at: 3)
        XCTAssertEqual(current.vmState, .running, "A stale menu cannot act on a different selection")
        try shot("account-menu-switch", MoreMenu(rt: target).frame(width: 180), model: model)
    }

    func testEnvironmentMenuFlagsRequireAProbeAndBoundNetwork() {
        XCTAssertEqual(EnvironmentMenu.Icon.derive(mode: .fixedNode, pending: false, location: "Berlin, DE"), .flag("🇩🇪"))
        for location in [nil, "Berlin", "Unknown, ZZ"] {
            XCTAssertEqual(EnvironmentMenu.Icon.derive(mode: .fixedNode, pending: false, location: location), .symbol("network"))
        }
        XCTAssertEqual(EnvironmentMenu.Icon.derive(mode: .fixedNode, pending: true, location: "Berlin, DE"), .symbol("network"))
        XCTAssertEqual(EnvironmentMenu.Icon.derive(mode: .offline, pending: false, location: "Berlin, DE"), .symbol("wifi.slash"))
        XCTAssertEqual(EnvironmentMenu.Icon.derive(mode: .hostDirect, pending: false, location: nil), .symbol("laptopcomputer"))
    }

    func testRenderAccountMenuCopyCommand() throws {
        var config = fixtureAccount()
        config.id = AccountID("claude")!
        config.displayName = "Claude"
        let (model, root) = try makeModel(readyBase: true, account: config)
        defer { dispose(model, root) }
        let account = try XCTUnwrap(model.selected)
        let other = fixtureAccount()
        try model.store.save(other)
        try model.setDefaultAccount(model.added(other))
        XCTAssertFalse(model.isDefault(account))
        model.selectedID = account.id
        let controller = EnvironmentMenu(model: model, current: account, cliInstalled: true)
        let management = try XCTUnwrap(controller.menu.item(withTitle: "管理环境")?.submenu)
        XCTAssertEqual(management.items.map(\.title), ["重命名", "导出备份", "复制终端命令", "设为命令行默认环境", "重置环境", "删除环境"])
        XCTAssertEqual(management.items[2].toolTip, account.id.cliAttachCommand)
        try shot("account-menu-copy-command", MoreMenu(rt: account).frame(width: 180), model: model)
    }

    func testRenderAccountMenuRestarting() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }
        let account = try XCTUnwrap(model.selected)
        let permit = try XCTUnwrap(account.beginOperation(.restart))
        defer { account.finishOperation(permit) }
        let menu = EnvironmentMenu(model: model, current: account).menu
        XCTAssertEqual(menu.items.first?.title, AccountTxn.Kind.restart.status)
        XCTAssertFalse(menu.items[1].isEnabled)
        XCTAssertFalse(menu.items[2].isEnabled)
        let rename = try XCTUnwrap(menu.item(withTitle: "管理环境")?.submenu?.item(withTitle: "重命名"))
        XCTAssertFalse(rename.isEnabled)
        for item in [menu.items[1], menu.items[2], rename] {
            XCTAssertEqual(item.toolTip, AccountTxn.Kind.restart.status)
            if #available(macOS 14.4, *) { XCTAssertNil(item.subtitle) }
            XCTAssertFalse(item.title.contains(AccountTxn.Kind.restart.status))
        }
        try shot("account-menu-restarting", MoreMenu(rt: account).frame(width: 180), model: model)
    }

    func testRenameAccountSheetFitsAndRenders() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }
        let account = try XCTUnwrap(model.selected)
        var other = fixtureAccount()
        other.id = AccountID("other")!
        other.displayName = "工作号"
        try model.store.save(other)
        _ = model.added(other)

        let normal = RenameAccountSheet(rt: account, initialName: "客户项目")
        let duplicate = RenameAccountSheet(rt: account, initialName: "工作号")
        for (label, view) in [("normal", normal), ("duplicate", duplicate)] {
            let size = fitting(view, model: model)
            XCTAssertEqual(size.width, 456, accuracy: 0.5, label)
            XCTAssertGreaterThan(size.height, 140, label)
            XCTAssertLessThanOrEqual(size.height, Self.sheetLimit, "\(label): \(size.height)pt")
        }

        try shot("rename-account-sheet", normal, model: model)
        try shot("rename-account-sheet-dark", normal, model: model, dark: true)
        try shot("rename-account-sheet-error", duplicate, model: model)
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

    func testRenderBrowserMaintenancePowerSwitch() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.hostDirect))
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        let owner = try XCTUnwrap(rt.beginOperation(.desktopApps))
        defer {
            rt.upgradeTask = nil
            rt.vmState = .stopped
            rt.finishOperation(owner)
            rt.teardown(error: nil)
        }
        model.tab = .overview
        rt.browserMaintenance = true
        rt.upgradeTask = Task {}
        rt.vmState = .starting
        rt.bootText = "正在启动…"
        XCTAssertEqual(rt.workspaceSidebarStatus, "正在启动…")
        XCTAssertFalse(rt.powerControl.switchBusy)
        for dark in [false, true] {
            let suffix = dark ? "-dark" : ""
            try shot("browser-start\(suffix)", RootView(), model: model, canvas: CGSize(width: 1180, height: 700), dark: dark)
            try shot("browser-minimum\(suffix)", RootView(), model: model, canvas: CGSize(width: 940, height: 600), dark: dark)
        }
    }

    /// The environment name, switch and Claude card agree through start, stop and a stop that timed out.
    func testRenderPowerTransitions() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.hostDirect))
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        defer { rt.teardown(error: nil) }
        model.tab = .overview
        let states: [(name: String, vmState: AccountRuntime.VMState, failed: Bool, text: String)] = [
            ("starting", .starting, false, "正在启动…"), ("stopping", .stopping, false, "正在关机…"),
            ("stop-timeout", .stopping, true, "关机未完成，请重启 cchouse"),
        ]
        for state in states {
            rt.vmState = state.vmState
            rt.stopWedged = state.failed
            XCTAssertEqual(rt.workspaceSidebarStatus, state.text)
            XCTAssertEqual(rt.claudeCard().text, state.text)
            XCTAssertEqual(rt.workspaceToolbarStatus, rt.powerControl.accessibilityValue)
            for dark in [false, true] {
                let suffix = dark ? "-dark" : ""
                try shot("power-\(state.name)\(suffix)", RootView(), model: model, canvas: CGSize(width: 1180, height: 700), dark: dark)
                try shot("power-\(state.name)-minimum\(suffix)", RootView(), model: model, canvas: CGSize(width: 940, height: 600), dark: dark)
            }
        }
        rt.stopWedged = false
        rt.vmState = .stopped
    }

    func testRenderShots() throws {
        let (model, root) = try makeModel()
        defer { dispose(model, root) }

        try withRepoAppIcon {
            try shot("setup-page-fresh", setupView(model, freshDownloading), model: model, canvas: Self.pageCanvas)
            try shot("setup-page-fresh-dark", setupView(model, freshDownloading), model: model, canvas: Self.pageCanvas, dark: true)
            try shot("setup-page-checking", setupView(model, freshChecking), model: model, canvas: Self.pageCanvas)
            try shot("setup-page-checking-dark", setupView(model, freshChecking), model: model, canvas: Self.pageCanvas, dark: true)
            try shot("setup-page-paused", setupView(model, freshPaused), model: model, canvas: Self.pageCanvas)
        }
        try shot("setup-sheet-fresh", setupView(model, freshDownloading, inSheet: true), model: model)
        try shot("setup-sheet-fresh-dark", setupView(model, freshDownloading, inSheet: true), model: model, dark: true)
        try shot("setup-sheet-checking", setupView(model, freshChecking, inSheet: true), model: model)
        try shot("setup-sheet-checking-dark", setupView(model, freshChecking, inSheet: true), model: model, dark: true)
        try shot("setup-sheet-paused", setupView(model, freshPaused, inSheet: true), model: model)
        try withRepoAppIcon {
            try shot("setup-page-installing", setupView(model, freshInstalling), model: model, canvas: Self.pageCanvas)
        }
        for (name, facts) in [("pausing", freshPausing), ("failed", freshFailed)] {
            for dark in [false, true] {
                let suffix = "\(name)\(dark ? "-dark" : "")"
                try withRepoAppIcon {
                    try shot("setup-page-\(suffix)", setupView(model, facts), model: model, canvas: Self.pageCanvas, dark: dark)
                }
                try shot("setup-sheet-\(suffix)", setupView(model, facts, inSheet: true), model: model, dark: dark)
            }
        }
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
        slow.steps = [.ok("2500ms"), .ok("Boston"), .ok("正常")]
        try shot("node-passed-high-latency", AccountEntrySheet(wizard: slow, restoreFlow: RestoreFlow(model: ready)), model: ready)
        let riskDate = ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z")!
        ready.networkPolicyCoordinator.commitFlagExitIP(ip: "198.51.100.7", reason: .banned, sourceEnvName: "示例环境",
                                                        affectedIDs: [], pauseAffected: false, at: riskDate)
        let risky = NodeWizard(model: ready, kind: .new, prefill: "socks5://192.0.2.10:1080",
                               result: .init(ip: "198.51.100.7", location: "Hong Kong", isp: "DigitalOcean, LLC",
                                             latencyMs: 142, countryCode: "HK"))
        risky.phase = .passed
        risky.steps = [.ok("142ms"), .ok("Hong Kong"), .ok("正常")]
        XCTAssertEqual(risky.spec.exitRisks?.map(\.kind), [.flaggedIP, .unsupportedRegion, .datacenterISP])
        let riskySheet = AccountEntrySheet(wizard: risky, restoreFlow: RestoreFlow(model: ready))
        XCTAssertLessThanOrEqual(fitting(riskySheet, model: ready).height, Self.sheetLimit)
        try shot("node-passed-exit-risk", riskySheet, model: ready)
        try shot("node-passed-exit-risk-dark", riskySheet, model: ready, dark: true)
        ready.unflagExitIP("198.51.100.7")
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
        try shot("preferences", PreferencesSheet(setup: workspace.baseSetup, claudeCache: workspace.claudeCache,
                                                 previewUpdate: .availableDefault,
                                                 previewCLIStatus: .notInstalled, previewUsage: Self.usageFixture),
                 model: workspace)
        try shot("preferences-cli-hint", PreferencesSheet(setup: workspace.baseSetup, claudeCache: workspace.claudeCache,
                                                          previewUpdate: .availableDefault,
                                                          previewCLIStatus: .installed(CLIInstaller.userLink),
                                                          previewUsage: Self.usageFixture),
                 model: workspace)
        let samplePresets = [
            RelayPresetSummary(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                               name: "东京中转", proto: "vless", endpointLabel: "relay-jp.example.com:443",
                               createdAt: Date(timeIntervalSince1970: 1_760_000_100)),
            RelayPresetSummary(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
                               name: "备用中转", proto: "trojan", endpointLabel: "198.51.100.10:443",
                               createdAt: Date(timeIntervalSince1970: 1_760_000_000)),
        ]
        let prefsPresets = PreferencesSheet(setup: workspace.baseSetup, claudeCache: workspace.claudeCache,
                                            previewUpdate: .availableDefault,
                                            previewCLIStatus: .notInstalled,
                                            previewUsage: Self.usageFixture,
                                            previewRelayPresets: samplePresets)
        XCTAssertLessThanOrEqual(fitting(prefsPresets, model: workspace).height, Self.sheetLimit)
        try shot("preferences-relay-presets", prefsPresets, model: workspace)
        try shot("preferences-relay-presets-dark", prefsPresets, model: workspace, dark: true)
        func linkCopy(_ tail: String, _ progress: BackupLinkDownloadStore.LocalCopy.Progress, _ bytes: UInt64) -> BackupLinkDownloadStore.LocalCopy {
            .init(id: tail, linkTail: tail, progress: progress, bytes: bytes, modified: Date(timeIntervalSince1970: 1_766_600_000),
                  directoryInode: 0, files: [:])
        }
        let prefsCopies = PreferencesSheet(setup: workspace.baseSetup, claudeCache: workspace.claudeCache,
                                           previewUpdate: .availableDefault, previewCLIStatus: .notInstalled,
                                           previewUsage: Self.usageFixture,
                                           previewLinkCopies: [linkCopy("k3Rw9x", .downloaded, 1_900_000_000),
                                                               linkCopy("Zq71bT", .partial(total: 1_900_000_000), 640_000_000),
                                                               linkCopy("p8LmV2", .mismatched, 912_000_000)])
        XCTAssertLessThanOrEqual(fitting(prefsCopies, model: workspace).height, Self.sheetLimit)
        try shot("preferences-link-copies", prefsCopies, model: workspace)
        try shot("preferences-link-copies-dark", prefsCopies, model: workspace, dark: true)
        try shot("node-binding-transition", NodeCard(rt: account, previewBinding: true), model: workspace, canvas: CGSize(width: 440, height: 110))
        let (updatingWelcome, updatingWelcomeRoot) = try makeModel(readyBase: true)
        defer { dispose(updatingWelcome, updatingWelcomeRoot) }
        updatingWelcome.claudeCache.setStateForTesting(.working(title: "正在下载…", detail: nil, fraction: 0.3))
        XCTAssertFalse(updatingWelcome.showsSetupPage)
        XCTAssertTrue(updatingWelcome.canCreateAccount)
        XCTAssertNil(updatingWelcome.welcomeDisabledReason)
        try shot("welcome-during-update", WelcomeView(), model: updatingWelcome, canvas: Self.pageCanvas)
    }

    func testRestorePreviewSkipBrowser() throws {
        let (model, root) = try makeModel(readyBase: true, runtimeUpdate: true)
        defer { dispose(model, root) }
        let newer = try XCTUnwrap(model.localChromiumMajor) + 1
        for hasClaude in [false, true] {
            let backup = BackupUXFixture.inspected(root: root, claude: hasClaude, chromiumMajor: newer)
            let flow = RestoreFlow(model: model, phase: .preview(backup), probeState: .passed(BackupUXFixture.probe))
            flow.displayName = backup.manifest.account.displayName
            XCTAssertFalse(flow.canRestore(backup))
            XCTAssertEqual(flow.contents(for: backup).browserLabel, "浏览器资料 · 已包含")
            if hasClaude {
                flow.claudeOnlyOverride = true
                XCTAssertTrue(flow.canRestore(backup))
                XCTAssertFalse(flow.contents(for: backup).restoreBrowserState)
                XCTAssertEqual(flow.contents(for: backup).browserLabel, "浏览器资料 · 已包含，本次跳过")
            }
            let view = AccountEntrySheet(wizard: NodeWizard(model: model, kind: .new, prefill: nil),
                                         restoreFlow: flow, mode: .restore)
            for dark in [false, true] {
                try shot("restore-newer-\(hasClaude)-\(dark)", view, model: model, dark: dark)
            }
            flow.claudeOnlyOverride = false
            XCTAssertTrue(flow.contents(for: backup).restoreBrowserState)
            XCTAssertFalse(flow.canRestore(backup))
        }
    }

    func testRenderBackupShots() throws {
        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        let (model, root) = try makeModel(readyBase: true, account: fixed)
        defer { dispose(model, root) }
        let runtime = try XCTUnwrap(model.selected)
        let replace = NodeWizard(model: model, kind: .replace(runtime), prefill: "socks5://192.0.2.10:1080")
        replace.phase = .passed
        replace.steps = [.ok("已连接"), .ok("192.0.2.10"), .ok("正常")]
        XCTAssertEqual(replace.spec.applyTitle, "更换")
        try shot("node-replace-confirm", NodeSheet(wizard: replace), model: model)

        // #472: swap-relay-only edit, unchanged IP confirmation, and drifted IP warning.
        var twoHop = fixed
        twoHop.proxy = .init(mode: "two_hop", proto: "socks5", endpointLabel: "SOCKS5 · 192.0.2.10:1080",
                             keychainRef: AccountConfig.keychainRef(for: twoHop.id))
        twoHop.lastProbe = .init(ip: "203.0.113.42", location: "Los Angeles, US", isp: "Residential ISP",
                                 latencyMs: 112, checkedAt: Date())
        let (swapModel, swapRoot) = try makeModel(readyBase: true, account: twoHop)
        defer { dispose(swapModel, swapRoot) }
        try swapModel.store.secrets.save(
            ProxySecret(exit: "socks5://exit_u:exit_p@192.0.2.10:1080", front: "trojan://old@198.51.100.10:443"),
            for: twoHop.id
        )
        _ = try swapModel.saveRelayPreset(name: "东京中转", uri: "vless://9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d@relay-jp.example.com:443")
        let swapRuntime = try XCTUnwrap(swapModel.selected)
        let swapEdit = NodeWizard(model: swapModel, kind: .replace(swapRuntime), prefill: nil)
        swapEdit.replacePath = .swapRelay
        let swapEditSheet = NodeSheet(wizard: swapEdit)
        XCTAssertLessThanOrEqual(fitting(swapEditSheet, model: swapModel).height, Self.sheetLimit)
        try shot("node-replace-swap-relay", swapEditSheet, model: swapModel)
        try shot("node-replace-swap-relay-dark", swapEditSheet, model: swapModel, dark: true)

        let swapUnchanged = NodeWizard(model: swapModel, kind: .replace(swapRuntime), prefill: nil,
                                       result: .init(ip: "203.0.113.42", location: "Los Angeles, US", isp: "Residential ISP", latencyMs: 96))
        swapUnchanged.replacePath = .swapRelay
        swapUnchanged.phase = .passed
        swapUnchanged.steps = [.ok("96ms"), .ok("Los Angeles, US"), .ok("正常")]
        XCTAssertEqual(swapUnchanged.spec.exitIPVerification?.tone, .unchanged)
        let swapUnchangedSheet = NodeSheet(wizard: swapUnchanged)
        XCTAssertLessThanOrEqual(fitting(swapUnchangedSheet, model: swapModel).height, Self.sheetLimit)
        try shot("node-replace-swap-relay-unchanged", swapUnchangedSheet, model: swapModel)

        let swapDrifted = NodeWizard(model: swapModel, kind: .replace(swapRuntime), prefill: nil,
                                     result: .init(ip: "198.51.100.250", location: "Tokyo, JP", isp: "Other ISP", latencyMs: 118))
        swapDrifted.replacePath = .swapRelay
        swapDrifted.phase = .passed
        swapDrifted.steps = [.ok("118ms"), .ok("Tokyo, JP"), .ok("正常")]
        XCTAssertEqual(swapDrifted.spec.exitIPVerification?.tone, .drifted)
        let swapDriftedSheet = NodeSheet(wizard: swapDrifted)
        XCTAssertLessThanOrEqual(fitting(swapDriftedSheet, model: swapModel).height, Self.sheetLimit)
        try shot("node-replace-swap-relay-drifted", swapDriftedSheet, model: swapModel)
        try shot("export-form", ExportBackupSheet(rt: runtime), model: model)
        try shot("export-done", ExportBackupSheet(rt: runtime, previewPhase: .done(URL(fileURLWithPath: "/tmp/audit-20261206.cchbackup"))),
                 model: model)
        try shot("restore-pick", AccountEntrySheet(model: model, mode: .restore, prefill: nil), model: model)

        // #335 backup-link new pages: both light and dark snapshots.
        let sampleReceipt = BackupLinkReceipt(
            linkID: "AbCdEfGhIjKlMnOpQrStUv",
            url: "https://cchouse.app/b/AbCdEfGhIjKlMnOpQrStUv",
            revokeToken: "rev_snapshot_fixture",
            size: 118 * 1_048_576,
            expiresAt: Date(timeIntervalSince1970: 1_797_676_200)
        )
        for dark in [false, true] {
            let suffix = dark ? "-dark" : ""
            runtime.externalSessionOpened()
            let connected = ExportBackupSheet(rt: runtime)
            XCTAssertLessThanOrEqual(fitting(connected, model: model).height, Self.sheetLimit)
            try shot("export-connected\(suffix)", connected, model: model, dark: dark)
            runtime.externalSessionClosed()
            let done = ExportBackupSheet(rt: runtime, previewPhase: .done(URL(fileURLWithPath: "/tmp/example.cchbackup"),
                                                                         randomPassword: "fixture"))
            XCTAssertLessThanOrEqual(fitting(done, model: model).height, Self.sheetLimit)
            try shot("export-done-random\(suffix)", done, model: model, dark: dark)
            try shot("export-uploading\(suffix)",
                     ExportBackupSheet(rt: runtime, previewPhase: .working(.init(stage: .uploading(completedBytes: 42 * 1_048_576, totalBytes: 118 * 1_048_576)), isLink: true)),
                     model: model, dark: dark)
            try shot("export-link-random\(suffix)",
                     ExportBackupSheet(rt: runtime, previewPhase: .linkCreated(sampleReceipt, randomPassword: "ABCD-EFGH-JKLM-NPQR-STUV-WXYZ")),
                     model: model, dark: dark)
            try shot("export-link-custom\(suffix)",
                     ExportBackupSheet(rt: runtime, previewPhase: .linkCreated(sampleReceipt, randomPassword: nil)),
                     model: model, dark: dark)
            // Issue #557: dead on the server, local record not cleared.
            let cleanup = BackupLinkRevocation(accountID: runtime.id, machineIDB64: runtime.config.machineIdB64, linkID: sampleReceipt.linkID)
            try shot("export-link-cleanup-failed\(suffix)",
                     ExportBackupSheet(rt: runtime,
                                       previewPhase: .linkCreated(sampleReceipt, randomPassword: "ABCD-EFGH-JKLM-NPQR-STUV-WXYZ",
                                                                  revokeNotice: "链接已撤销。", isRevoked: true),
                                       previewCleanup: cleanup),
                     model: model, dark: dark)
            // The form after reopening, with that record still on disk.
            try model.store.saveBackupLinkRecord(
                BackupLinkRecord(accountMachineIDB64: runtime.config.machineIdB64,
                                 active: .init(linkID: sampleReceipt.linkID, url: sampleReceipt.url, revokeToken: sampleReceipt.revokeToken,
                                               createdAt: Date(), expiresAt: Date().addingTimeInterval(86_400))),
                for: runtime.id
            )
            let reopened = ExportBackupSheet(rt: runtime)
            XCTAssertLessThanOrEqual(fitting(reopened, model: model).height, Self.sheetLimit)
            try shot("export-form-previous-link\(suffix)", reopened, model: model, dark: dark)
            let links = BackupLinkStore(paths: runtime.paths)
            try links.deleteIfMatches(runtime.id, machineIdB64: runtime.config.machineIdB64)
            XCTAssertEqual(links.read(runtime.id), .missing)

            let wrongPw = RestoreFlow(model: model)
            wrongPw.sourceInput = sampleReceipt.url
            wrongPw.passphrase = "wrong-pass"
            wrongPw.passphraseError = BackupLinkError.wrongPassword.userMessage
            try shot("restore-link-wrong-password\(suffix)",
                     AccountEntrySheet(wizard: NodeWizard(model: model, kind: .new, prefill: nil), restoreFlow: wrongPw, mode: .restore),
                     model: model, dark: dark)

            let expired = RestoreFlow(model: model)
            expired.sourceInput = sampleReceipt.url
            expired.passphrase = "fixture-pass"
            expired.sourceError = BackupLinkError.linkExpiredOrUsed.userMessage
            try shot("restore-link-expired\(suffix)",
                     AccountEntrySheet(wizard: NodeWizard(model: model, kind: .new, prefill: nil), restoreFlow: expired, mode: .restore),
                     model: model, dark: dark)

            let downloading = RestoreFlow(model: model, phase: .downloading(receivedBytes: 42 * 1_048_576, totalBytes: 118 * 1_048_576))
            try shot("restore-downloading\(suffix)",
                     AccountEntrySheet(wizard: NodeWizard(model: model, kind: .new, prefill: nil), restoreFlow: downloading, mode: .restore),
                     model: model, dark: dark)

            let interrupted = RestoreFlow(model: model, phase: .downloadInterrupted(receivedBytes: 42 * 1_048_576, totalBytes: 118 * 1_048_576))
            try shot("restore-download-interrupted\(suffix)",
                     AccountEntrySheet(wizard: NodeWizard(model: model, kind: .new, prefill: nil), restoreFlow: interrupted, mode: .restore),
                     model: model, dark: dark)
        }
        // Verify longest MB numbers (1023 MB / 1024 MB) do not wrap to an orphan line.
        let normalHeight = fitting(
            AccountEntrySheet(wizard: NodeWizard(model: model, kind: .new, prefill: nil),
                              restoreFlow: RestoreFlow(model: model, phase: .downloadInterrupted(receivedBytes: 42 * 1_048_576, totalBytes: 118 * 1_048_576)),
                              mode: .restore),
            model: model
        ).height
        let longestHeight = fitting(
            AccountEntrySheet(wizard: NodeWizard(model: model, kind: .new, prefill: nil),
                              restoreFlow: RestoreFlow(model: model, phase: .downloadInterrupted(receivedBytes: 1023 * 1_048_576, totalBytes: 1024 * 1_048_576)),
                              mode: .restore),
            model: model
        ).height
        XCTAssertEqual(longestHeight, normalHeight, "1023 MB / 1024 MB should fit on the same line without wrapping")

        let restore = RestoreFlow(model: model)
        restore.selectedURL = URL(fileURLWithPath: "/tmp/audit-20261206.cchbackup")
        XCTAssertEqual(restore.sourceInput, "audit-20261206.cchbackup")
        try shot("account-entry-restore",
                 AccountEntrySheet(wizard: NodeWizard(model: model, kind: .new, prefill: nil), restoreFlow: restore, mode: .restore),
                 model: model)

        let inspected = BackupUXFixture.inspected(root: root)
        XCTAssertEqual(inspected.endpointPreview, "SOCKS5 · 192.0.2.10:1080")
        let states: [(String, RestoreFlow.ProbeState)] = [
            ("restore-preview-ok", .passed(BackupUXFixture.probe)),
            ("restore-preview-failed", .failed("检测失败：网络用户名或密码错误")),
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
        base: 2_400_000_000, downloads: 718_000_000, accounts: [(name: "示例环境", bytes: 1_200_000_000)])

    func testOverviewShortCardActionsFollowColumnLayout() throws {
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        let valueSelector = NSSelectorFromString("accessibilityValue")
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApp.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }

        func actionOffset(account: AccountConfig, width: CGFloat, status: String, action: String) throws -> CGFloat {
            let (model, root) = try makeModel(readyBase: true, account: account)
            defer { dispose(model, root) }
            let overview = OverviewView(rt: try XCTUnwrap(model.selected))
            let view = host(overview, model: model)
            let bounds = CGRect(x: 0, y: 0, width: width, height: 600)
            let window = NSWindow(contentRect: bounds.offsetBy(dx: -10_000, dy: -10_000),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.contentView = nil; window.close() }
            view.frame = bounds
            settle(view, seconds: 0.3)

            var statusFrame: CGRect?
            var actionFrame: CGRect?
            func visit(_ node: AnyObject, depth: Int) {
                guard depth < 40 else { return }
                let label = node.accessibilityLabel?() ?? node.accessibilityTitle?()
                if node.accessibilityRole?() == .button, label == action {
                    actionFrame = node.accessibilityFrame?()
                }
                if node.accessibilityRole?() == .staticText {
                    let value = (node as? NSObject)?.perform(valueSelector)?.takeUnretainedValue() as? String
                    if value == status || label == status { statusFrame = node.accessibilityFrame?() }
                }
                for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject, depth: depth + 1) }
            }
            visit(view, depth: 0)
            let button = try XCTUnwrap(actionFrame, action)
            let text = try XCTUnwrap(statusFrame, status)
            XCTAssertGreaterThan(button.midX, text.midX, action)
            return text.midY - button.midY
        }

        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        fixed.lastProbe = BackupUXFixture.probe
        for (account, status, action) in [
            (fixed, "已关机", "启动并登录"),
            (fixtureAccount(.offline), "离线", "绑定网络"),
            (fixtureAccount(.hostDirect), "本机网络", "绑定网络"),
        ] {
            let wide = try actionOffset(account: account, width: 760, status: status, action: action)
            let narrow = try actionOffset(account: account, width: 759, status: status, action: action)
            XCTAssertGreaterThan(wide, 12, "\(status): the action sits below the text in two columns")
            XCTAssertLessThan(narrow, 4, "\(status): the action stays in the heading or text row in one column")
        }
    }

    /// 概览 for a bound fixed node, its browser-only Claude session (with the account guestd read offline, #169),
    /// and one still waiting for its node (Issue #150 O1, #161).
    func testRenderFolderReauthorization() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        let project = root.appendingPathComponent("demo-projects/workspace")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let folder = FolderPolicy.makeFolder(try FolderPolicy.inspect(project.path), existing: [])
        rt.config.sharedFolders = [folder]
        rt.folderIssues[folder.id] = "目录已变化"
        let card = FoldersCard(rt: rt).padding(20).frame(width: Self.pageCanvas.width).background(Palette.canvas)
        for dark in [false, true] {
            let name = dark ? "folder-reauth-dark" : "folder-reauth-light"
            try shot(name, card, model: model, dark: dark)
        }
    }

    func testRenderOverviewMaintenanceNotes() throws {
        var account = fixtureAccount(.hostDirect)
        account.baseVersion = "13.20261204.1"
        account.baseDiskSHA256 = String(repeating: "a", count: 64)
        let (model, root) = try makeModel(readyBase: true, account: account)
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: file))
        rt.upgradeManifest = { manifest }
        let target = try XCTUnwrap(rt.systemUpgradeTarget)
        let browser = try XCTUnwrap(AccountUpgrade(manifest: manifest, paths: rt.paths, id: rt.id).browserTarget)
        model.tab = .overview
        func render(_ state: String) throws {
            for dark in [false, true] {
                let suffix = dark ? "-dark" : "-light"
                try shot("overview-maintenance-\(state)-wide\(suffix)", RootView(), model: model,
                         canvas: CGSize(width: 1180, height: 700), dark: dark)
                try shot("overview-maintenance-\(state)-minimum\(suffix)", RootView(), model: model,
                         canvas: CGSize(width: 940, height: 600), dark: dark)
            }
        }
        rt.systemUpdateIssue = (target, .modified)
        rt.browserUpdateIssue = (.init(source: "156.0.8078.114-1~deb13u1", target: browser), .blocked)
        XCTAssertNotNil(rt.systemUpdateNote(remedy: nil))
        XCTAssertNotNil(rt.browserUpdateNote)
        try render("both")

        rt.browserUpdateIssue = (.init(source: "156.0.8078.114-1~deb13u1", target: browser), .macSpace)
        XCTAssertTrue(try XCTUnwrap(rt.browserUpdateNote).contains("24 小时"))
        try render("browser-space")

        try Data("fixture".utf8).write(to: rt.paths.disk(rt.id))
        try MaintenanceRegistrationSample.movedEmpty.prepare(rt)
        rt.browserUpdateIssue = nil
        rt.systemUpdateIssue = (target, .diskMismatch)
        XCTAssertFalse(model.desktopRowVisible(for: rt))
        XCTAssertNotNil(rt.systemUpdateNote(remedy: nil))
        try render("registration")
    }

    func testRenderOverviewShots() throws {
        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        fixed.lastProbe = BackupUXFixture.probe
        let (model, root) = try makeModel(readyBase: true, account: fixed)
        defer { dispose(model, root) }
        let wide = CGSize(width: 900, height: 600)
        try shot("overview-fixed", OverviewView(rt: try XCTUnwrap(model.selected)), model: model, canvas: wide)
        // #614: a full environment names its own disk, in both appearances and in the single-column layout.
        let spaceRuntime = try XCTUnwrap(model.selected), vm = UUID()
        spaceRuntime.vmState = .running
        spaceRuntime.readyVM = vm
        spaceRuntime.guestSpace = .init(vm: vm, freeBytes: 858_993_459, low: true)
        XCTAssertNotNil(model.spaceNote(for: spaceRuntime))
        for dark in [false, true] {
            for (layout, canvas) in [("wide", wide), ("narrow", CGSize(width: 720, height: 600))] {
                try shot("overview-space-\(layout)-\(dark ? "dark" : "light")", OverviewView(rt: spaceRuntime),
                         model: model, canvas: canvas, dark: dark)
            }
        }
        spaceRuntime.guestSpace = nil
        spaceRuntime.readyVM = nil
        spaceRuntime.vmState = .stopped
        // Issues #161 / #169: Claude Code logged out while the account's browser holds a claude.ai session, in the
        // wide 2+1 layout so the browser card is shown at equal height beside the node card.
        let browser = ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserEmail: "alice@example.invalid", browserPlan: "Max")
        XCTAssertGreaterThanOrEqual(wide.width, OverviewView.twoColumnMinWidth)
        try shot("overview-browser-session",
                 OverviewView(rt: try XCTUnwrap(model.selected), claudePreview: .init(vmState: .running, status: browser)),
                 model: model, canvas: wide)
        // The other browser sub-states in the narrow 2+1 card: a long email truncates in the middle while the
        // capsule keeps its width; email only; plan only; and nothing verified (the #161 fallback).
        let rt = try XCTUnwrap(model.selected)
        let longEmail = "alice.with.a.very.long.mailbox.name@subdomain.example.invalid"
        let states = [
            ClaudeStatus(loggedIn: nil),
            ClaudeStatus(loggedIn: true),
            ClaudeStatus(loggedIn: true, email: longEmail, plan: "Pro", usageCache: [
                try XCTUnwrap(ClaudeStatus.Window(period: .fiveHour, percent: 26,
                                                  reset: Date().addingTimeInterval(3600), now: Date())),
            ]),
            ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserEmail: longEmail, browserPlan: "Max 20x"),
            ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserEmail: "alice@example.invalid", browserPlan: "Free"),
            ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserEmail: "alice@example.invalid"),
            ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserPlan: "Team"),
            ClaudeStatus(loggedIn: false, browserLoggedIn: true),
        ]
        try shot("claude-environment-usage", CachedUsage(status: states[2]), model: model)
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
        try shot("overview-pending-dark", OverviewView(rt: pendingRuntime), model: pendingModel, canvas: Self.pageCanvas, dark: true)

        // While that restore is still running the page looks as if there were no marker.
        let restore = try XCTUnwrap(pendingRuntime.beginOperation(.restore))
        defer { pendingRuntime.finishOperation(restore) }
        let restoring = try [false, true].map { dark in
            try shot("overview-restoring" + (dark ? "-dark" : ""), OverviewView(rt: pendingRuntime), model: pendingModel,
                     canvas: Self.pageCanvas, dark: dark, stableWithin: .seconds(2))
        }
        try pendingModel.store.clearRestorePending(pending.id)
        pendingRuntime.refreshRestoreMarkers()
        XCTAssertFalse(pendingRuntime.restorePending)
        for (dark, png) in zip([false, true], restoring) {
            let name = "overview-restoring-unmarked" + (dark ? "-dark" : "")
            let unmarked = try shot(name, OverviewView(rt: pendingRuntime), model: pendingModel,
                                    canvas: Self.pageCanvas, dark: dark, stableWithin: .seconds(2))
            try assertSamePNG(name, expected: png, actual: unmarked)
        }
    }

    /// Issue #387 & #534: clipboard sync is built-in always-on (no Overview card, no browser capsule toggle,
    /// no focus-stealing Ctrl-V modal), retaining the invisible focus gate while removing the #387 top paste banner (#534).
    func testSourceLintClipboardBuiltInAlwaysOnWithoutClutterAndKeepsFocusGate() throws {
        let tabs = try source("UI/Tabs.swift")
        XCTAssertFalse(tabs.contains("ClipboardCard"), "Overview must not render a dedicated Clipboard card")
        XCTAssertFalse(tabs.contains("setClipboardSync"), "No clipboard toggle plumbing in Tabs.swift")
        XCTAssertFalse(tabs.contains(".clipboardSync"), "No OverviewSpec.clipboardSync control")
        XCTAssertFalse(tabs.contains("点击页面后可粘贴"), "Issue #534 supersedes #387: no top clipboard-paused paste banner")
        XCTAssertFalse(tabs.contains("中文输入"), "Issue #662: no button floats over the guest page")

        let control = try source("ControlServer.swift")
        XCTAssertFalse(control.contains("presentImagePasteAlert"), "Remove focus-stealing Ctrl-V image paste modal")
        XCTAssertFalse(control.contains("activate(ignoringOtherApps:"), "ControlServer must never steal app focus")

        let clipboard = try source("ClipboardOAuthCoordinator.swift")
        XCTAssertTrue(clipboard.contains("ClipboardPolicy.mayExchange"), "Keep ClipboardPolicy foreground focus gate")
    }

    @MainActor func testDesktopOAuthRespectsModalAndAccountOperationGates() throws {
        let account = fixtureAccount(.hostDirect)
        let (model, root) = try makeModel(account: account)
        defer { dispose(model, root) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.clipboardOAuthCoordinator.hostPasteboard = { board }
        let rt = try XCTUnwrap(model.runtime(account.id))
        model.selectedID = rt.id
        rt.applyUIPreviewState(mode: .hostDirect, claude: nil)
        model.desktopPreview = .init(account: rt.id, installed: true, window: true)
        model.hostHooks.isAppActive = { true }
        model.hostHooks.isMainWindowKey = { true }
        let receive = try XCTUnwrap(rt.desktopApps.onOAuth)

        model.tab = .application
        model.sheet = .extensions
        receive(.browserOpened)
        XCTAssertEqual(model.tab, .application, "A sheet also guards the switch to Browser")
        XCTAssertFalse(model.clipboardPaused.contains(rt.id))
        model.sheet = nil

        model.tab = .application
        model.noteUserGesture(rt)
        model.dialog = .error("示例")
        receive(.browserOpened)
        XCTAssertEqual(model.tab, .application)
        XCTAssertFalse(model.clipboardPaused.contains(rt.id))
        model.dialog = nil

        model.tab = .browser
        model.noteUserGesture(rt)
        rt.onGuestEvent?(rt, .browserOpened)
        receive(.appActivated)
        XCTAssertEqual(model.tab, .application, "An ordinary page event never supersedes Desktop activation")
        XCTAssertTrue(model.clipboardPaused.contains(rt.id))

        model.tab = .application
        model.noteUserGesture(rt)
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        receive(.browserOpened)
        XCTAssertEqual(model.tab, .application)
        XCTAssertFalse(model.clipboardPaused.contains(rt.id), "A refused event must not change clipboard state")
        rt.finishOperation(permit)

        receive(.browserOpened)
        XCTAssertEqual(model.tab, .browser)
        XCTAssertTrue(model.clipboardPaused.contains(rt.id))
        receive(.appActivated)
        XCTAssertEqual(model.tab, .application)
    }

    @MainActor func testDesktopFirstInstallCanRetryAfterAccountStartFails() async throws {
        let account = fixtureAccount(.hostDirect)
        let (model, root) = try makeModel(account: account)
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.runtime(account.id))
        rt.preparationBlocksStart = { true }
        let digest = String(repeating: "a", count: 64)
        let app = try JSONDecoder().decode(DesktopAppIndex.Entry.self, from: Data("""
        {"id":"claude-desktop","name":"Claude Desktop","version":"1.0.0","min_app_version":"0.1.0",
         "variants":[{"base_disk_id":"\(digest)","architecture":"arm64","manifest_sha256":"\(digest)",
         "manifest_size":1,"artifacts":[{"sha256":"\(digest)","size":1,
         "url":"https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/example.deb"}]}]}
        """.utf8))
        let selection = DesktopArtifactStore.Selection(
            app: app, variant: try XCTUnwrap(app.variants.first),
            authorization: .init(appVersion: app.version, manifestDigest: digest, indexSerial: 1,
                                 indexDigest: digest, expiresAt: "2099-01-01T00:00:00Z")
        )
        let key = ObjectIdentifier(rt)
        model.openDesktop(rt, replacing: selection)
        let deadline = ContinuousClock.now + .seconds(2)
        while model.desktopActions[key]?.work != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let failure = try XCTUnwrap(model.desktopActions[key]?.failure)
        XCTAssertEqual(failure, .install)
        XCTAssertEqual(DesktopAppRowSpec.derive(.init(failure: failure, stopped: true)).open, .firstInstall)
        XCTAssertEqual(DesktopAppRowSpec.derive(.init(failure: .open)).open, .disabled)
        XCTAssertEqual(rt.vmState, .stopped)
    }

    @MainActor func testDesktopTabFollowsTheSelectedDiskRegistration() throws {
        let account = fixtureAccount(.hostDirect)
        let (model, root) = try makeModel(account: account)
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.runtime(account.id))
        let directory = rt.paths.accountDir(rt.id)
        let disk = rt.paths.disk(rt.id)
        try Data(count: 4096).write(to: disk)
        model.selectedID = rt.id
        XCTAssertEqual(model.visibleTabs, AppModel.Tab.standard)
        var registration = try DesktopAppRegistration.admitDevice(in: directory, root: root, disk: DesktopDiskIdentity(disk: disk))
        registration.apps = [.init(version: "1.0.0", digest: String(repeating: "a", count: 64))]
        try registration.write(in: directory, root: root)
        rt.desktopApps.refreshRegistration()
        model.setTab(.application)
        XCTAssertEqual(model.visibleTab, .application)
        XCTAssertEqual(rt.vmState, .stopped, "Selecting the app workspace must not boot the VM")
        model.sheet = .extensions
        XCTAssertFalse(model.canSelectWorkspaceTab(.application))
        XCTAssertTrue(GuestDisplayView.isHostShortcut(key: "4", modifiers: [.command], tabs: model.visibleTabs))
        model.sheet = nil
        model.selectedID = nil
        XCTAssertEqual(model.visibleTab, .overview)
        model.selectedID = rt.id
        model.setTab(.application)
        try Data(count: 8192).write(to: disk, options: .atomic)
        rt.desktopApps.refreshRegistration()
        XCTAssertTrue(rt.desktopApps.presentation.diskMismatch)
        XCTAssertFalse(rt.desktopApps.presentation.recordUnreadable)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.text, DesktopAppUX.diskMismatch)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.note, DesktopAppUX.diskMismatchScope)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.remedy, .exportBackup)
        XCTAssertEqual(model.visibleTab, .overview)
        XCTAssertFalse(GuestDisplayView.isHostShortcut(key: "4", modifiers: [.command], tabs: model.visibleTabs))
        try Data("{corrupt".utf8).write(to: directory.appendingPathComponent(CCHPaths.accountDesktopAppsName), options: .atomic)
        rt.desktopApps.refreshRegistration()
        XCTAssertFalse(rt.desktopApps.presentation.diskMismatch)
        XCTAssertTrue(rt.desktopApps.presentation.recordUnreadable)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.text, "应用状态无法读取")
    }

    @MainActor func testCommandFourKeepsKeyPairsAcrossDesktopAvailabilityChanges() throws {
        let account = fixtureAccount(.hostDirect)
        let (model, root) = try makeModel(account: account)
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.runtime(account.id))
        model.selectedID = rt.id
        let view = rt.displayView()
        view.inputRuntimeOverride = rt
        defer { view.inputRuntimeOverride = nil }
        var hid: [NSEvent.EventType] = []
        view.hidEventSink = { if $0.keyCode == 21 { hid.append($0.type) } }
        func key(_ type: NSEvent.EventType, repeating: Bool = false) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .command, timestamp: 0,
                             windowNumber: 0, context: nil, characters: "4", charactersIgnoringModifiers: "4",
                             isARepeat: repeating, keyCode: 21)!
        }
        view.keyDown(with: key(.keyDown))
        model.desktopPreview = .init(account: rt.id, installed: true, window: false)
        model.sheet = .extensions
        view.keyDown(with: key(.keyDown, repeating: true))
        view.keyUp(with: key(.keyUp))
        XCTAssertEqual(hid, [.keyDown, .keyDown, .keyUp])

        hid.removeAll()
        view.keyDown(with: key(.keyDown)) // Fourth tab visible, but its command is blocked by the sheet.
        view.keyDown(with: key(.keyDown, repeating: true))
        model.desktopPreview = nil
        view.invalidateShortcutRouting()
        view.keyUp(with: key(.keyUp))
        XCTAssertTrue(hid.isEmpty)
        model.sheet = nil
        view.keyDown(with: key(.keyDown))
        view.invalidateShortcutRouting()
        view.keyUp(with: key(.keyUp))
        XCTAssertEqual(hid, [.keyDown, .keyUp])
    }

    func testExtensionsRollbackPrompt() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.hostDirect))
        defer { dispose(model, root) }
        for dark in [false, true] {
            let image = try renderFreshBitmap(
                ServiceRollbackPrompt(version: "0.1.6071", confirm: {})
                    .frame(width: 210).fixedSize(horizontal: false, vertical: true),
                model: model, dark: dark)
            XCTAssertGreaterThan(image.pixelsHigh, 0)
            XCTAssertGreaterThan(Set(try rgba(image)).count, 2)
        }
    }

    /// Issue #367: desktop app rows in overview and the extensions sheet use a neutral SF Symbol icon
    /// instead of a monogram fallback, while service extensions keep both artifact icon.png and monogram fallback.
    @MainActor func testDesktopAppRowsUseNeutralIconInsteadOfMonogram() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.hostDirect))
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected ?? model.runtimes.first)

        func leadingStripRGBA(_ bitmap: NSBitmapImageRep, widthPoints: CGFloat, totalWidthPoints: CGFloat) throws -> Data {
            let image = try XCTUnwrap(bitmap.cgImage)
            let scale = CGFloat(image.width) / totalWidthPoints
            let cropWidth = Int((widthPoints * scale).rounded(.down))
            XCTAssertGreaterThan(cropWidth, 0)
            let cropped = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: cropWidth, height: image.height)))
            return try rgba(NSBitmapImageRep(cgImage: cropped))
        }

        let desktopRow = DesktopAppRowSpec.derive(.init(installed: true, knownActive: false))
        let cardWidth: CGFloat = 560
        for dark in [false, true] {
            let claudeCard = try renderFreshBitmap(
                ExtensionsCard(rt: rt, preview: nil, application: ("Claude Desktop", desktopRow))
                    .frame(width: cardWidth).fixedSize(horizontal: false, vertical: true),
                model: model, dark: dark)
            let zebraCard = try renderFreshBitmap(
                ExtensionsCard(rt: rt, preview: nil, application: ("Zebra Desktop", desktopRow))
                    .frame(width: cardWidth).fixedSize(horizontal: false, vertical: true),
                model: model, dark: dark)
            XCTAssertEqual(claudeCard.pixelsWide, zebraCard.pixelsWide)
            XCTAssertEqual(claudeCard.pixelsHigh, zebraCard.pixelsHigh)
            XCTAssertEqual(try leadingStripRGBA(claudeCard, widthPoints: 46, totalWidthPoints: cardWidth),
                           try leadingStripRGBA(zebraCard, widthPoints: 46, totalWidthPoints: cardWidth),
                           "Overview desktop app row icon must be neutral (not name monogram) in dark=\(dark)")

            let claudeApp = ExtensionsSheetSpec.IndexItem(id: DesktopGuest.appID, name: "Claude Desktop",
                                                          version: "1.0.0", description: nil)
            let zebraApp = ExtensionsSheetSpec.IndexItem(id: DesktopGuest.appID, name: "Zebra Desktop",
                                                         version: "1.0.0", description: nil)
            let claudeSheet = try renderFreshBitmap(
                ExtensionsSheet(catalog: model.extensionsCatalog,
                                preview: .derive(listing: .loaded([]), library: []),
                                applicationPreview: .derive(listing: .loaded([claudeApp]), library: [])),
                model: model, dark: dark)
            let zebraSheet = try renderFreshBitmap(
                ExtensionsSheet(catalog: model.extensionsCatalog,
                                preview: .derive(listing: .loaded([]), library: []),
                                applicationPreview: .derive(listing: .loaded([zebraApp]), library: [])),
                model: model, dark: dark)
            XCTAssertEqual(claudeSheet.pixelsWide, zebraSheet.pixelsWide)
            XCTAssertEqual(claudeSheet.pixelsHigh, zebraSheet.pixelsHigh)
            XCTAssertEqual(try leadingStripRGBA(claudeSheet, widthPoints: 62, totalWidthPoints: SheetLayout.standardWidth),
                           try leadingStripRGBA(zebraSheet, widthPoints: 62, totalWidthPoints: SheetLayout.standardWidth),
                           "Extensions sheet desktop app row icon must be neutral (not name monogram) in dark=\(dark)")
        }

        // Service extension without icon.png continues to use monogram fallback.
        let alphaFacts = PluginRowSpec.Facts(phase: .running, enabled: true, toggleAllowed: true, guestReady: true)
        let alphaServiceCard = try renderFreshBitmap(
            ExtensionsCard(rt: rt, preview: .rows([(name: "Alpha Service", spec: .derive(alphaFacts, name: "Alpha Service"))]))
                .frame(width: cardWidth).fixedSize(horizontal: false, vertical: true),
            model: model)
        let zebraServiceCard = try renderFreshBitmap(
            ExtensionsCard(rt: rt, preview: .rows([(name: "Zebra Service", spec: .derive(alphaFacts, name: "Zebra Service"))]))
                .frame(width: cardWidth).fixedSize(horizontal: false, vertical: true),
            model: model)
        XCTAssertNotEqual(try leadingStripRGBA(alphaServiceCard, widthPoints: 46, totalWidthPoints: cardWidth),
                          try leadingStripRGBA(zebraServiceCard, widthPoints: 46, totalWidthPoints: cardWidth),
                          "Service extension without icon.png must still fall back to monogram")

        let alphaServiceItem = ExtensionsSheetSpec.IndexItem(id: "alpha-http", name: "Alpha Service",
                                                             version: "0.1.0", description: nil)
        let zebraServiceItem = ExtensionsSheetSpec.IndexItem(id: "zebra-http", name: "Zebra Service",
                                                             version: "0.1.0", description: nil)
        let alphaServiceSheet = try renderFreshBitmap(
            ExtensionsSheet(catalog: model.extensionsCatalog,
                            preview: .derive(listing: .loaded([alphaServiceItem]), library: [])),
            model: model)
        let zebraServiceSheet = try renderFreshBitmap(
            ExtensionsSheet(catalog: model.extensionsCatalog,
                            preview: .derive(listing: .loaded([zebraServiceItem]), library: [])),
            model: model)
        XCTAssertNotEqual(try leadingStripRGBA(alphaServiceSheet, widthPoints: 62, totalWidthPoints: SheetLayout.standardWidth),
                          try leadingStripRGBA(zebraServiceSheet, widthPoints: 62, totalWidthPoints: SheetLayout.standardWidth),
                          "Extensions sheet service row without icon.png must still fall back to monogram")

        // Service extension with sealed artifact icon.png continues to render icon.png.
        let entry = try ExtensionsUXFixture.entry()
        var library = PluginLibrary()
        library.plugins = [entry]
        model.store.pluginLibrary = library
        var settings = AccountPluginSettings()
        settings.plugins[entry.id] = .init(enabled: false)
        try settings.write(rt.id, in: rt.paths)
        rt.plugins.refreshListeners()
        let sheetItem = ExtensionsSheetSpec.InstalledItem(id: entry.id, name: entry.name, version: entry.version,
                                                          description: entry.description, local: false)
        let sheetWithoutIcon = try renderFreshBitmap(
            ExtensionsSheet(catalog: model.extensionsCatalog,
                            preview: .derive(listing: .loaded([]), library: [sheetItem])),
            model: model)
        let cardWithoutIcon = try renderFreshBitmap(
            ExtensionsCard(rt: rt).frame(width: cardWidth).fixedSize(horizontal: false, vertical: true),
            model: model)
        let artifact = try installSampleIcon(for: entry, in: model.store.paths)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: artifact.path) }
        let sheetWithIcon = try renderFreshBitmap(
            ExtensionsSheet(catalog: model.extensionsCatalog,
                            preview: .derive(listing: .loaded([]), library: [sheetItem])),
            model: model)
        let cardWithIcon = try renderFreshBitmap(
            ExtensionsCard(rt: rt).frame(width: cardWidth).fixedSize(horizontal: false, vertical: true),
            model: model)
        XCTAssertNotEqual(try leadingStripRGBA(sheetWithoutIcon, widthPoints: 62, totalWidthPoints: SheetLayout.standardWidth),
                          try leadingStripRGBA(sheetWithIcon, widthPoints: 62, totalWidthPoints: SheetLayout.standardWidth),
                          "Extensions sheet service row must still load sealed artifact icon.png")
        XCTAssertNotEqual(try leadingStripRGBA(cardWithoutIcon, widthPoints: 46, totalWidthPoints: cardWidth),
                          try leadingStripRGBA(cardWithIcon, widthPoints: 46, totalWidthPoints: cardWidth),
                          "Overview service row must still load sealed artifact icon.png")

        // Neutral desktop icon differs from monogram fallback and adapts across light/dark and increased contrast.
        var renderedSymbols: [Bool: Data] = [:]
        for dark in [false, true] {
            let symbol = try renderFreshBitmap(
                PluginIconView(name: "Claude Desktop", artifact: nil, paths: model.store.paths, size: 24,
                               fallback: .desktopApp, contrastOverride: .standard),
                model: model, size: CGSize(width: 24, height: 24), dark: dark)
            let monogram = try renderFreshBitmap(
                PluginIconView(name: "Claude Desktop", artifact: nil, paths: model.store.paths, size: 24,
                               contrastOverride: .standard),
                model: model, size: CGSize(width: 24, height: 24), dark: dark)
            let highContrast = try renderFreshBitmap(
                PluginIconView(name: "Claude Desktop", artifact: nil, paths: model.store.paths, size: 24,
                               fallback: .desktopApp, contrastOverride: .increased),
                model: model, size: CGSize(width: 24, height: 24), dark: dark)
            let symbolRGBA = try rgba(symbol)
            renderedSymbols[dark] = symbolRGBA
            XCTAssertNotEqual(symbolRGBA, try rgba(monogram),
                              "Desktop app symbol icon must visually differ from monogram in dark=\(dark)")
            XCTAssertNotEqual(symbolRGBA, try rgba(highContrast),
                              "Desktop app symbol icon must respond to increased contrast in dark=\(dark)")
        }
        XCTAssertNotEqual(renderedSymbols[false], renderedSymbols[true],
                          "Desktop app symbol icon must adapt between light and dark appearances")
    }

    @MainActor func testRenderDesktopAppShots() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.hostDirect))
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected ?? model.runtimes.first)
        model.selectedID = rt.id
        let size = CGSize(width: 720, height: 700)
        let unchanged = try shot("desktop-overview-none", OverviewView(rt: rt), model: model, canvas: size)
        model.desktopPreview = .init(account: try XCTUnwrap(AccountID("other")), installed: true, window: true)
        let otherAccount = try shot("desktop-overview-none", OverviewView(rt: rt), model: model, canvas: size)
        XCTAssertEqual(unchanged, otherAccount, "Another account's installation leaves this account's empty overview pixel-identical")
        model.desktopPreview = nil
        var library = PluginLibrary()
        library.plugins = [try ExtensionsUXFixture.entry()]
        model.store.pluginLibrary = library
        for dark in [false, true] {
            let suffix = dark ? "-dark" : ""
            model.desktopPreview = .init(account: rt.id, installed: true, window: !dark)
            let size = CGSize(width: dark ? 759 : 760, height: 820)
            try shot("desktop-overview" + suffix, OverviewView(rt: rt), model: model, canvas: size, dark: dark)
            try shot("desktop-card-narrow" + suffix,
                     ExtensionsCard(rt: rt, preview: Self.runningCard, application: model.desktopRow(for: rt))
                        .padding(12).frame(width: 473).fixedSize(horizontal: false, vertical: true),
                     model: model, dark: dark)
            for (phase, facts) in [
                ("wait", DesktopAppRowSpec.Facts(installed: true, work: .opening, progressText: DesktopAppUX.opening,
                                                 environment: DesktopAppUX.keyringUnavailable)),
                ("timeout", DesktopAppRowSpec.Facts(installed: true, failure: .keyringTimeout,
                                                    environment: DesktopAppUX.keyringUnavailable))
            ] {
                try shot("desktop-keyring-" + phase + suffix,
                         ExtensionsCard(rt: rt, preview: Self.runningCard, application: (DesktopAppUX.shortName, .derive(facts)))
                            .padding(12).frame(width: 473).fixedSize(horizontal: false, vertical: true),
                         model: model, dark: dark)
            }
            try shot("desktop-workspace-stopped" + suffix, DesktopAppWorkspace(rt: rt), model: model,
                     canvas: CGSize(width: 600, height: 475), dark: dark)
            model.desktopPreview = .init(account: rt.id, installed: true, window: false, active: false)
            for state in [AccountRuntime.VMState.stopped, .running] {
                rt.setVMStateForTesting(state)
                try shot("desktop-workspace-update-\(state)" + suffix, DesktopAppWorkspace(rt: rt), model: model,
                         canvas: CGSize(width: 600, height: 475), dark: dark)
            }
            rt.setVMStateForTesting(.stopped)
            model.desktopPreview = nil
        }
    }

    func testRenderDesktopRecoveryShots() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount(.hostDirect))
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        let item = ExtensionsSheetSpec.InstalledItem(id: DesktopGuest.appID, name: DesktopAppUX.name,
                                                    version: "1.0.0", description: nil, local: false,
                                                    removal: .pendingUninstall)
        let pending = DesktopExtensionsCatalog.spec(listing: .loaded([]), library: [item])
        for dark in [false, true] {
            let suffix = dark ? "-dark" : ""
            let row = DesktopAppRowSpec.derive(.init(reconnect: true, installed: true, knownActive: dark))
            try shot("desktop-reconnect" + suffix,
                     ExtensionsCard(rt: rt, preview: Self.runningCard, application: (DesktopAppUX.name, row))
                        .padding(12).frame(width: 473).fixedSize(horizontal: false, vertical: true),
                     model: model, dark: dark)
            let grants: [DesktopAppRowSpec.Facts] = [
                .init(diskMismatch: true, canGrant: true, stopped: true),
                .init(diskMismatch: true, canGrant: true),
                .init(diskMismatch: true, canGrant: true, grantScheduled: true),
                .init(installed: true, installationIncomplete: true),
                .init(installed: true, installationConflict: true)
            ]
            for (index, facts) in grants.enumerated() {
                try shot("desktop-grant-\(index)" + suffix,
                         ExtensionsCard(rt: rt, preview: Self.runningCard, application: (DesktopAppUX.name, .derive(facts)))
                            .padding(12).frame(width: 473).fixedSize(horizontal: false, vertical: true),
                         model: model, dark: dark)
            }
            let mismatch = DesktopAppRowSpec.derive(.init(diskMismatch: true, stopped: dark))
            try shot("desktop-disk-mismatch" + suffix,
                     ExtensionsCard(rt: rt, preview: Self.runningCard, application: (DesktopAppUX.name, mismatch))
                        .padding(12).frame(width: dark ? 473 : 640).fixedSize(horizontal: false, vertical: true),
                     model: model, dark: dark)
            let spaceMac = DesktopAppRowSpec.derive(.init(failure: .space(.mac(requiredBytes: 2_100_000_000))))
            try shot("desktop-space-mac" + suffix,
                     ExtensionsCard(rt: rt, preview: Self.runningCard, application: (DesktopAppUX.name, spaceMac))
                        .padding(12).frame(width: dark ? 473 : 640).fixedSize(horizontal: false, vertical: true),
                     model: model, dark: dark)
            let spaceAccount = dark
                ? DesktopAppRowSpec.derive(.init(failure: .space(.accountInodes(requiredInodes: 5_120))))
                : DesktopAppRowSpec.derive(.init(installed: true, knownActive: true, canExit: true,
                                                 failure: .space(.accountBytes(requiredBytes: 3_200_000_000)), update: true))
            try shot("desktop-space-account" + suffix,
                     ExtensionsCard(rt: rt, preview: Self.runningCard, application: (DesktopAppUX.name, spaceAccount))
                        .padding(12).frame(width: dark ? 473 : 640).fixedSize(horizontal: false, vertical: true),
                     model: model, dark: dark)
            let spaceCheckFailed = dark
                ? DesktopAppRowSpec.derive(.init(installed: true, failure: .space(.checkFailed(.account))))
                : DesktopAppRowSpec.derive(.init(failure: .space(.checkFailed(.mac))))
            try shot("desktop-space-check-failed" + suffix,
                     ExtensionsCard(rt: rt, preview: Self.runningCard, application: (DesktopAppUX.name, spaceCheckFailed))
                        .padding(12).frame(width: dark ? 473 : 640).fixedSize(horizontal: false, vertical: true),
                     model: model, dark: dark)
            try shot("desktop-resume-stopped" + suffix,
                     ExtensionsSheet(catalog: model.extensionsCatalog, preview: Self.extensionsSheetFixture,
                                     applicationPreview: pending), model: model, dark: dark)
            let oneClickStates: [(String, DesktopAppRowSpec)] = [
                ("一键更新安装（运行中）", DesktopAppRowSpec.derive(.init(upgradeInstall: true))),
                ("系统组件更新中", DesktopAppRowSpec.derive(.init(work: .installing, progressText: "正在更新系统组件…"))),
                ("下载进度", DesktopAppRowSpec.derive(.init(work: .installing, progressText: "正在下载 48%"))),
                ("暂无兼容版本（可重检）", DesktopAppRowSpec.derive(.init(authorization: DesktopAppUX.unsupported))),
            ]
            try shot("desktop-oneclick-upgrade" + suffix,
                     VStack(alignment: .leading, spacing: 8) {
                         ForEach(oneClickStates.indices, id: \.self) { index in
                             Text(oneClickStates[index].0).font(.system(size: 11)).foregroundStyle(Palette.ink3)
                             ExtensionsCard(rt: rt, preview: nil, application: (DesktopAppUX.name, oneClickStates[index].1))
                                 .fixedSize(horizontal: false, vertical: true)
                         }
                     }
                     .frame(width: dark ? 473 : 600).padding(16).background(Palette.canvas),
                     model: model, dark: dark)
            let recoveryStates: [(String, DesktopAppRowSpec)] = [
                ("系统文件被改过（列明变更文件）", DesktopAppRowSpec.derive(.init(
                    environment: DesktopAppUX.upgradeSkippedModified,
                    upgradeModifiedPaths: ["/home/claude/.bash_profile"]
                ))),
                ("自动更新未完成（可重试与查看日志）", DesktopAppRowSpec.derive(.init(
                    environment: DesktopAppUX.upgradeSkippedFailed
                ))),
            ]
            try shot("desktop-upgrade-recovery" + suffix,
                     VStack(alignment: .leading, spacing: 8) {
                         ForEach(recoveryStates.indices, id: \.self) { index in
                             Text(recoveryStates[index].0).font(.system(size: 11)).foregroundStyle(Palette.ink3)
                             ExtensionsCard(rt: rt, preview: nil, application: (DesktopAppUX.name, recoveryStates[index].1))
                                 .fixedSize(horizontal: false, vertical: true)
                         }
                     }
                     .frame(width: dark ? 473 : 600).padding(16).background(Palette.canvas),
                     model: model, dark: dark)
        }
    }

    func testRenderDesktopExtensionGroupShots() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        let service = ExtensionsSheetSpec.IndexItem(id: "hello-http", name: "Hello HTTP", version: "0.2.0",
                                                    description: "示例 HTTP 扩展")
        var library = PluginLibrary()
        library.plugins = [try ExtensionsUXFixture.entry()]
        model.store.pluginLibrary = library
        let installed = ExtensionsCatalog.installedItems(library)
        for dark in [false, true] {
            let progress = ExtensionsSheetSpec.progress(received: 1_200_000, total: 3_400_000)
            let services = ExtensionsSheetSpec.derive(listing: .loaded([service]), library: installed,
                                                       updateVersions: [service.id: service.version],
                                                       updating: dark ? [service.id: .progress(progress)] : [:])
            let applications = DesktopUXPreview.sheet(applicationFailure: dark).applications
            let suffix = dark ? "-dark" : ""
            try shot("desktop-extension-groups" + suffix,
                     ExtensionsSheet(catalog: model.extensionsCatalog, preview: services, applicationPreview: applications),
                     model: model, dark: dark)
            let pending = ExtensionsSheetSpec.InstalledItem(id: DesktopGuest.appID, name: DesktopAppUX.name,
                                                           version: "1.0.0", description: nil, local: false,
                                                           removal: dark ? .pendingCleanup : .pendingAccounts(["工作环境"]))
            let resume = DesktopExtensionsCatalog.spec(listing: .loaded([]), library: [pending])
            try shot("desktop-resume-removal" + suffix,
                     ExtensionsSheet(catalog: model.extensionsCatalog, preview: services, applicationPreview: resume),
                     model: model, dark: dark)
        }
    }

    static let extensionsSheetFixture = ExtensionsSheetSpec.derive(
        listing: .loaded([.init(id: "hello-http", name: "Hello HTTP", version: "0.2.0", description: "示例 HTTP 扩展")]),
        library: [.init(id: "hello-http-dev", name: "Hello HTTP Dev", version: "0.1.0-dev", description: "本地开发包",
                        local: true)])

    private static func cardRow(_ facts: PluginRowSpec.Facts) -> ExtensionsCard.Preview {
        .rows([(name: "Hello HTTP", spec: .derive(facts, name: "Hello HTTP"))])
    }

    private static let runningCard = cardRow(.init(phase: .running, enabled: true, toggleAllowed: true, guestReady: true,
                                                   port: 43125, hostEligible: true))
    private static let activationCard = ExtensionsCard.Preview.rows([
        (name: "Hello HTTP", spec: .derive(.init(phase: .running, enabled: true, toggleAllowed: true,
                                                port: 43125, hostEligible: true, ownership: .verified,
                                                runtimeAvailability: .forwarding, hasRestoreRecord: true), name: "Hello HTTP")),
        (name: "Example Relay", spec: .derive(.init(phase: .waitingVM, enabled: true, toggleAllowed: true,
                                                    hostEligible: true, ownership: nil), name: "Example Relay")),
        (name: "Example Adapter", spec: .derive(.init(phase: .stopped, enabled: false, toggleAllowed: true,
                                                      hostEligible: true, ownership: .restorePending,
                                                      hasRestoreRecord: true), name: "Example Adapter")),
    ])

    private func withActivatedCard(_ test: @MainActor (AppModel, AccountRuntime, PluginLibrary.Entry, URL) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/tmp/cch-card-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let home = root.appendingPathComponent("host-home")
        let activation = PluginHostActivation(paths: paths, home: home)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore(), hostActivation: activation)
        try store.prepareDirectories()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try store.save(fixtureAccount())
        let model = try AppModel(paths: paths, secrets: store.secrets, hostActivation: activation)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        let entry = try ExtensionsUXFixture.entry()
        let artifact = try ExtensionsUXFixture.installHostManifest(for: entry, in: paths)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: artifact.path) }
        var library = PluginLibrary()
        library.plugins = [entry]
        model.store.pluginLibrary = library
        var settings = AccountPluginSettings()
        settings.plugins[entry.id] = .init(enabled: true)
        try settings.write(rt.id, in: paths)
        rt.plugins.refreshListeners()
        let credential = try PluginSecrets(paths: paths).create(rt.id, plugin: entry.id, instance: settings.accountInstanceUUID)
        let reference = PluginHostActivation.Reference(account: rt.id, accountInstanceUUID: settings.accountInstanceUUID,
                                                       pluginID: entry.id, tokenVersion: credential.tokenVersion)
        try activation.use(reference, endpoint: .init(port: credential.hostPort, token: credential.token)) {
            HostPluginActivation.endpoint(for: $0, in: paths)
        }
        try test(model, rt, entry, XCTUnwrap(activation.watchedSettingsFile))
    }

    func testActivatedCardKeepsCheckedActionDuringRefresh() throws {
        try withActivatedCard { model, rt, _, file in
            let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
            _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
            defer { _ = NSApp.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
            let view = host(ExtensionsCard(rt: rt), model: model)
            let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 560, height: 260),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.contentView = nil; window.close() }
            func labels() -> [String] {
                var result: [String] = []
                func visit(_ node: AnyObject, depth: Int) {
                    guard depth < 40 else { return }
                    if let label = node.accessibilityLabel?() ?? node.accessibilityTitle?(),
                       label.contains(PluginRowSpec.HostCheckbox.title) { result.append(label) }
                    for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject, depth: depth + 1) }
                }
                visit(view, depth: 0)
                return result
            }
            @MainActor func waitForStatus(_ status: String) -> [String]? {
                let expected = ["\(PluginRowSpec.HostCheckbox.title)，\(status)"]
                let deadline = ContinuousClock.now + .seconds(4)
                var current = labels()
                while current != expected, ContinuousClock.now < deadline {
                    settle(view)
                    current = labels()
                }
                guard current == expected else {
                    XCTFail("等待 \(expected) 超时，实际标签为 \(current)")
                    return nil
                }
                return current
            }
            guard let verified = waitForStatus("暂不可用") else { return }
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            settle(view, seconds: 0.03)
            XCTAssertEqual(labels(), verified)
            try Data().write(to: file.deletingLastPathComponent().appendingPathComponent("unrelated"))
            settle(view, seconds: 0.04)
            XCTAssertEqual(labels(), verified)
            settle(view, seconds: 0.25)
            XCTAssertEqual(labels(), verified)
            try Data("{}".utf8).write(to: file, options: .atomic)
            _ = waitForStatus("需要处理")
        }
    }

    func testActivatedCardFirstInterruptedUseNeedsRecoveryGuidance() throws {
        try withActivatedCard { model, rt, entry, file in
            // Recreate the pre-rename state of a first use. There is no previous target.
            let staged = file.deletingLastPathComponent().appendingPathComponent(".host-activation-\(UUID().uuidString).tmp")
            try FileManager.default.moveItem(at: file, to: staged)
            var info = stat()
            XCTAssertEqual(lstat(staged.path, &info), 0)
            let state = rt.paths.pluginHostActivationFile
            var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
            record["pending"] = ["device": info.st_dev, "inode": info.st_ino, "staged_name": staged.lastPathComponent]
            let bytes = try JSONSerialization.data(withJSONObject: record)
            try FileOps.writeAtomically(bytes, to: state, mode: 0o600)
            let activation = model.store.hostActivation
            for _ in 0..<2 {
                let snapshot = HostPluginActivation.snapshot(activation, in: rt.paths)
                XCTAssertEqual(snapshot.ownership, .restorePending)
                XCTAssertNil(snapshot.reference)
                let spec = PluginRowSpec.derive(ExtensionsCard.facts(entry, rt: rt, activation: snapshot), name: entry.name)
                let checkbox = try XCTUnwrap(spec.hostCheckbox)
                XCTAssertFalse(checkbox.isOn || checkbox.isEnabled)
                XCTAssertEqual(checkbox.recovery, .guide)
                XCTAssertEqual(checkbox.status, "需要处理")
            }
            let guidance = PluginRowSpec.HostCheckbox.interruptedUseGuidance
            XCTAssertTrue(guidance.contains("核对本机 Claude Code 设置"))
            XCTAssertTrue(guidance.contains("cch plugin unuse"))
            XCTAssertFalse(guidance.contains("仅一项匹配"))
            XCTAssertTrue(try Data(contentsOf: state) == bytes)
            XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
            XCTAssertNil(try model.plugins.unuse())
            XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertEqual(HostPluginActivation.snapshot(activation, in: rt.paths), .absent)
        }
    }

    func testActivatedCardRefreshOrderingAndAccountChange() throws {
        try withActivatedCard { model, rt, entry, file in
            let activation = model.store.hostActivation
            @MainActor func read() -> HostActivationSnapshot { HostPluginActivation.snapshot(activation, in: rt.paths) }
            let reads = ExtensionsCard.ActivationReads()
            reads.select(rt.id)
            let verified = read()
            reads.accept(verified, for: rt.id, revision: reads.revision)
            @MainActor func checkbox(forwarding: Bool) throws -> PluginRowSpec.HostCheckbox {
                var facts = ExtensionsCard.facts(entry, rt: rt, activation: reads.snapshot(for: rt.id))
                // Exercise the same card state with a forwarding projection, without starting a VM.
                if forwarding {
                    facts.phase = .running
                    facts.runtimeAvailability = .forwarding
                }
                return try XCTUnwrap(PluginRowSpec.derive(facts, name: entry.name).hostCheckbox)
            }
            for forwarding in [false, true] {
                let checked = try checkbox(forwarding: forwarding)
                XCTAssertTrue(checked.isOn && checked.isEnabled)
                XCTAssertNil(checked.recovery)
                XCTAssertTrue(checked.accessibilityLabel.contains(forwarding ? "已接入" : "暂不可用"))
                for _ in 0..<16 {
                    reads.refresh()
                    XCTAssertEqual(try checkbox(forwarding: forwarding), checked)
                    reads.accept(read(), for: rt.id, revision: reads.revision)
                    XCTAssertEqual(try checkbox(forwarding: forwarding), checked)
                }
            }
            reads.refresh()
            let stale = reads.revision
            var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            var env = try XCTUnwrap(document["env"] as? [String: Any])
            env.removeValue(forKey: PluginHostActivation.Key.authToken.rawValue)
            document["env"] = env
            let edited = try JSONSerialization.data(withJSONObject: document)
            try edited.write(to: file)
            reads.refresh()
            XCTAssertTrue(try checkbox(forwarding: false).isOn)
            XCTAssertThrowsError(try activation.unuse { $0.account == rt.id && $0.pluginID == entry.id }) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .changed)
            }
            XCTAssertTrue(try Data(contentsOf: file) == edited)
            reads.accept(read(), for: rt.id, revision: reads.revision)
            reads.accept(verified, for: rt.id, revision: stale)
            XCTAssertEqual(try checkbox(forwarding: false).recovery, .check)
            let other = try XCTUnwrap(AccountID("other"))
            XCTAssertNil(reads.snapshot(for: other))
            reads.select(other)
            reads.accept(verified, for: rt.id, revision: reads.revision)
            XCTAssertNil(reads.snapshot(for: other))
            reads.accept(read(), for: other, revision: reads.revision)
            let row = try XCTUnwrap(reads.snapshot(for: other)).projected(account: other, pluginID: entry.id,
                                                                          installed: true, runtime: .forwarding)
            XCTAssertEqual(row.ownership, .unconfigured)
            reads.select(rt.id)
            XCTAssertNil(reads.snapshot(for: rt.id))
        }
    }

    func testExtensionsCardFirstReadAndUnverifiedRecord() async throws {
        let (model, root) = try makeModel(account: fixtureAccount())
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        let entry = try ExtensionsUXFixture.entry()
        let artifact = try ExtensionsUXFixture.installHostManifest(for: entry, in: rt.paths)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: artifact.path) }
        func row(_ snapshot: HostActivationSnapshot?) -> PluginRowSpec {
            .derive(ExtensionsCard.facts(entry, rt: rt, activation: snapshot), name: entry.name)
        }
        XCTAssertNil(row(ExtensionsCard.ActivationReads().snapshot(for: rt.id)).hostCheckbox)
        let reading = try XCTUnwrap(PluginRowSpec.derive(.init(phase: .waitingVM, enabled: true, toggleAllowed: true,
                                                               hostEligible: true, ownership: nil), name: entry.name).hostCheckbox)
        XCTAssertNil(reading.recovery)
        XCTAssertEqual(reading.status, "暂不可用")
        XCTAssertFalse(reading.isEnabled || reading.isOn)
        XCTAssertFalse(reading.accessibilityLabel.contains("无法确认接入状态"))
        XCTAssertFalse(reading.accessibilityLabel.contains("服务可用"))

        let home = root.appendingPathComponent("host-home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let activation = PluginHostActivation(paths: rt.paths, home: home)
        var settings = AccountPluginSettings()
        settings.plugins[entry.id] = .init(enabled: true)
        try settings.write(rt.id, in: rt.paths)
        let credential = try PluginSecrets(paths: rt.paths).create(rt.id, plugin: entry.id, instance: settings.accountInstanceUUID)
        let reference = PluginHostActivation.Reference(account: rt.id, accountInstanceUUID: settings.accountInstanceUUID,
                                                       pluginID: entry.id, tokenVersion: credential.tokenVersion)
        try activation.use(reference, endpoint: .init(port: credential.hostPort, token: credential.token)) {
            HostPluginActivation.endpoint(for: $0, in: rt.paths)
        }
        func read() -> HostActivationSnapshot { HostPluginActivation.snapshot(activation, in: rt.paths) }
        let file = try XCTUnwrap(activation.watchedSettingsFile)
        let directory = open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY)
        defer { close(directory) }
        XCTAssertEqual(flock(directory, LOCK_EX | LOCK_NB), 0)
        let locked = row(read())
        XCTAssertTrue(locked.hasRestoreRecord)
        XCTAssertEqual(locked.hostCheckbox?.status, "需要处理")
        XCTAssertEqual(locked.hostCheckbox?.recovery, .retry)
        var reads = 0
        let recovered = try await ExtensionsCard.readActivation {
            reads += 1
            let snapshot = read()
            if reads == 1 { XCTAssertEqual(flock(directory, LOCK_UN), 0) }
            return snapshot
        }
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(recovered.ownership, .verified)
        XCTAssertTrue(try XCTUnwrap(row(recovered).hostCheckbox).isOn)
        let lock = open(rt.paths.pluginHostActivationDir.appendingPathComponent(".host-activation.lock").path, O_RDONLY)
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        reads = 0
        let busy = try await ExtensionsCard.readActivation { reads += 1; return read() }
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(row(busy).hostCheckbox?.recovery, .retry)
        XCTAssertEqual(flock(lock, LOCK_UN), 0)
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var env = try XCTUnwrap(document["env"] as? [String: Any])
        env.removeValue(forKey: PluginHostActivation.Key.authToken.rawValue)
        document["env"] = env
        try JSONSerialization.data(withJSONObject: document).write(to: file)
        reads = 0
        let partial = try await ExtensionsCard.readActivation { reads += 1; return read() }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(row(partial).hostCheckbox?.recovery, .check)
        try Data("{".utf8).write(to: file)
        XCTAssertEqual(row(read()).hostCheckbox?.recovery, .retry)
    }

    func testExtensionsCardObservesFirstHostActivationAndRestore() async throws {
        let (model, root) = try makeModel(account: fixtureAccount())
        defer { dispose(model, root) }
        let paths = model.store.paths
        let account = try XCTUnwrap(model.selected).id
        let home = root.appendingPathComponent("host-home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let activation = PluginHostActivation(paths: paths, home: home)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginHostActivationDir.path))

        let id = "hello-http"
        var settings = AccountPluginSettings()
        settings.plugins[id] = .init(enabled: true)
        try settings.write(account, in: paths)
        let credential = try PluginSecrets(paths: paths).create(account, plugin: id, instance: settings.accountInstanceUUID)
        let reference = PluginHostActivation.Reference(account: account, accountInstanceUUID: settings.accountInstanceUUID,
                                                       pluginID: id, tokenVersion: credential.tokenVersion)
        let initial = expectation(description: "The card starts observing before the first activation")
        let used = expectation(description: "The card sees the new activation record")
        let unused = expectation(description: "The card sees the activation record removed")
        var pending: XCTestExpectation? = initial
        var expected = HostOwnership.unconfigured
        let observer = Task {
            await ExtensionsCard.ActivationReads().observe(account, in: paths, activation: activation) {
                let snapshot = HostPluginActivation.snapshot(activation, in: paths)
                if snapshot.ownership == expected {
                    pending?.fulfill()
                    pending = nil
                }
                return snapshot
            }
        }
        defer { observer.cancel() }

        await fulfillment(of: [initial], timeout: 3)
        pending = used
        expected = .verified
        try activation.use(reference, endpoint: .init(port: credential.hostPort, token: credential.token)) {
            HostPluginActivation.endpoint(for: $0, in: paths)
        }
        await fulfillment(of: [used], timeout: 3)
        let file = try XCTUnwrap(activation.watchedSettingsFile)
        let directory = file.deletingLastPathComponent()
        let original = try Data(contentsOf: file)
        func edit(_ label: String, _ ownership: HostOwnership, change: () throws -> Void) async throws {
            let changed = expectation(description: label)
            expected = ownership
            pending = changed
            try change()
            await fulfillment(of: [changed], timeout: 3)
        }
        try await edit("in-place edit", .drifted) { try Data("{}".utf8).write(to: file) }
        try await edit("atomic replacement", .verified) { try original.write(to: file, options: .atomic) }
        try await edit("file deletion", .missing) { try FileManager.default.removeItem(at: file) }
        try await edit("file recreation", .verified) { try original.write(to: file) }
        try await edit("parent deletion", .missing) { try FileManager.default.removeItem(at: directory) }
        try await edit("parent recreation", .verified) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try original.write(to: file)
        }
        try await edit("rebound inode", .drifted) { try Data("{}".utf8).write(to: file) }
        pending = unused
        expected = .unconfigured
        _ = try activation.unuse()
        await fulfillment(of: [unused], timeout: 3)
    }

    func testExtensionsCardRefusalCopiesManualConfigurationWithPrivateMarker() throws {
        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        let (model, root) = try makeModel(account: fixed)
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        let id = "hello-http"
        var settings = AccountPluginSettings()
        settings.plugins[id] = .init(enabled: true)
        try settings.write(rt.id, in: rt.paths)
        let secrets = PluginSecrets(paths: rt.paths)
        let credential = try secrets.create(rt.id, plugin: id, instance: settings.accountInstanceUUID)
        let manual = """
        也可复制连接配置手动设置：
        ANTHROPIC_BASE_URL=http://127.0.0.1:\(credential.hostPort)
        ANTHROPIC_AUTH_TOKEN=<复制后粘贴>
        """
        let failure = HostPluginActivation.UseFailure(reason: .conflict("apiKeyHelper"), port: credential.hostPort, plugin: id,
                                                          account: rt.id)
        let fallback = try XCTUnwrap(ExtensionsCard.ManualConfiguration(failure: failure, rt: rt, id: id))
        XCTAssertEqual(fallback.title, "无法自动设置 Claude Code")
        XCTAssertEqual(fallback.message, "~/.claude/settings.json 中的 apiKeyHelper 与扩展冲突，请先移除\n\n" + manual)
        XCTAssertFalse(fallback.message.contains(credential.token))

        let unsafe = HostPluginActivation.UseFailure(reason: .unsafeSettings, port: credential.hostPort, plugin: id,
                                                         account: rt.id)
        XCTAssertTrue(try XCTUnwrap(ExtensionsCard.ManualConfiguration(failure: unsafe, rt: rt, id: id)).message.hasSuffix(manual))
        for reason in [PluginHostActivation.Failure.foreignActivation, .changed, .io, .invalidState,
                       .loopbackInUse("http://127.0.0.1:3425", stashKeys: [])] {
            let plain = HostPluginActivation.UseFailure(reason: reason, port: credential.hostPort, plugin: id,
                                                          account: rt.id)
            XCTAssertNil(ExtensionsCard.ManualConfiguration(failure: plain, rt: rt, id: id))
        }

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(fallback.copy(in: rt.paths, to: pasteboard))
        XCTAssertTrue(pasteboard.types?.contains(BackupPassphraseClipboard.pluginMarker) == true)
        XCTAssertTrue(pasteboard.string(forType: .string) == """
        ANTHROPIC_BASE_URL=http://127.0.0.1:\(credential.hostPort)
        ANTHROPIC_AUTH_TOKEN=\(credential.token)
        """)
        pasteboard.clearContents()
        settings.plugins[id] = .init(enabled: false)
        try settings.write(rt.id, in: rt.paths)
        XCTAssertFalse(fallback.copy(in: rt.paths, to: pasteboard), "a disabled extension can no longer supply a token")
        XCTAssertNil(pasteboard.string(forType: .string))
    }

    func testExtensionsSheetKeepsInitialFailureVisibleWithoutLocalRecords() throws {
        let (model, root) = try makeModel(readyBase: true)
        defer { dispose(model, root) }
        func height(_ listing: ExtensionsSheetSpec.Listing, library: [ExtensionsSheetSpec.InstalledItem]? = []) -> CGFloat {
            let applications = DesktopExtensionsCatalog.spec(listing: listing, library: library)
            return fitting(ExtensionsSheet(catalog: model.extensionsCatalog, preview: Self.extensionsSheetFixture,
                                           applicationPreview: applications), model: model).height
        }

        let empty = height(.loaded([]))
        XCTAssertEqual(height(.loading), empty, accuracy: 0.5, "Desktop loading leaves the service-only list unchanged")
        XCTAssertGreaterThan(height(.failed("无法连接")), empty, "Show the application error and retry above services")
        XCTAssertGreaterThan(height(.loading, library: nil), empty, "An unreadable desktop library keeps a visible group")
    }

    /// 扩展 (docs/ux/README.md §11.2): the sheet reachable with 0 accounts.
    func testRenderExtensionsSheetShots() throws {
        let (empty, emptyRoot) = try makeModel(readyBase: true)
        defer { dispose(empty, emptyRoot) }
        XCTAssertTrue(empty.runtimes.isEmpty, "fixture: 0 accounts")
        XCTAssertEqual(empty.store.pluginLibrary?.plugins.count, 0)
        let official = ExtensionsSheetSpec.IndexItem(id: "hello-http", name: "Hello HTTP", version: "0.2.0",
                                                     description: "示例 HTTP 扩展")
        let installed = ExtensionsSheetSpec.InstalledItem(id: official.id, name: official.name, version: "0.1.0",
                                                            description: official.description, local: false)
        let progress = ExtensionsSheetSpec.progress(received: 1_200_000, total: 3_400_000)
        let listed = ExtensionsSheetSpec.derive(
            listing: .loaded([official,
                              .init(id: "hello-http-extra", name: "Hello HTTP Extra", version: "0.1.0", description: nil),
                              .init(id: "hello-http-next", name: "Hello HTTP Next", version: "0.3.0", description: nil,
                                    block: .updateRequired)]),
            library: [installed,
                      .init(id: "hello-http-legacy", name: "Hello HTTP Legacy", version: "0.0.9", description: nil,
                            local: false),
                      .init(id: "hello-http-dev", name: "Hello HTTP Dev", version: "0.1.0-dev", description: "本地开发包",
                            local: true, removal: .active)],
            installing: ["hello-http-extra": progress],
            updateVersions: [official.id: official.version])
        let updating = ExtensionsSheetSpec.derive(listing: .loaded([official]), library: [installed],
                                                   updateVersions: [official.id: official.version],
                                                   updating: [official.id: .progress(progress)])
        let cancelling = ExtensionsSheetSpec.derive(listing: .loaded([official]), library: [installed],
                                                     updateVersions: [official.id: official.version],
                                                     updating: [official.id: .cancelling(waitingForTrial: true)],
                                                     account: .init(name: "工作环境", access: .allowed, installedPluginIDs: [official.id]))
        // An installed service keeps its artifact icon when it has an update or the official index is unavailable.
        let artifactEntry = try ExtensionsUXFixture.entry()
        let artifact = try installSampleIcon(for: artifactEntry, in: empty.store.paths)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: artifact.path) }
        var installedLibrary = PluginLibrary()
        installedLibrary.plugins = [artifactEntry]
        empty.store.pluginLibrary = installedLibrary
        for dark in [false, true] {
            try shot("extensions-sheet" + (dark ? "-dark" : ""),
                     ExtensionsSheet(catalog: empty.extensionsCatalog, preview: listed), model: empty, dark: dark)
            try shot("extensions-sheet-updating" + (dark ? "-dark" : ""),
                     ExtensionsSheet(catalog: empty.extensionsCatalog, preview: updating), model: empty, dark: dark)
            try shot("extensions-sheet-cancelling" + (dark ? "-dark" : ""),
                     ExtensionsSheet(catalog: empty.extensionsCatalog, preview: cancelling), model: empty, dark: dark)
        }
        let failed = ExtensionsSheetSpec.derive(listing: .failed("无法连接"), library: ExtensionsCatalog.installedItems(installedLibrary))
        let failedApps = DesktopExtensionsCatalog.spec(listing: .failed("无法连接"), library: [])
        try shot("extensions-sheet-failed",
                 ExtensionsSheet(catalog: empty.extensionsCatalog, preview: failed, applicationPreview: failedApps), model: empty)
        try shot("extensions-sheet-unreadable",
                 ExtensionsSheet(catalog: empty.extensionsCatalog, preview: .derive(listing: .loading, library: nil)), model: empty)
        let unsupportedApp = ExtensionsSheetSpec.IndexItem(id: DesktopGuest.appID, name: DesktopAppUX.name,
                                                           version: "1.0", description: nil, block: .unsupported(DesktopAppUX.unsupported))
        try shot("extensions-sheet-unavailable",
                 ExtensionsSheet(catalog: empty.extensionsCatalog, preview: listed,
                                 applicationPreview: .derive(listing: .loaded([unsupportedApp]), library: [])), model: empty)
        let loadingApps = DesktopExtensionsCatalog.spec(listing: .loading, library: [])
        try shot("extensions-sheet-loading",
                 ExtensionsSheet(catalog: empty.extensionsCatalog, preview: .derive(listing: .loading, library: []),
                                 applicationPreview: loadingApps), model: empty)

        // Account mode: subtitle「安装到「工作环境」」with mixed install/remove/update buttons and desktop app group.
        let cachedOther = ExtensionsSheetSpec.InstalledItem(id: "hello-http-extra", name: "Hello HTTP Extra", version: "0.1.0",
                                                            description: "已缓存未装入此环境", local: false)
        let desktopAppItem = ExtensionsSheetSpec.IndexItem(id: DesktopGuest.appID, name: DesktopAppUX.name, version: "1.0.0", description: nil)
        let desktopCached = ExtensionsSheetSpec.InstalledItem(id: DesktopGuest.appID, name: DesktopAppUX.name, version: "1.0.0",
                                                              description: nil, local: false)
        let accountMixedServices = ExtensionsSheetSpec.derive(
            listing: .loaded([official,
                              .init(id: "hello-http-extra", name: "Hello HTTP Extra", version: "0.1.0", description: "已缓存未装入此环境"),
                              .init(id: "hello-http-new", name: "Hello HTTP New", version: "0.3.0", description: "尚未下载"),
                              .init(id: "hello-http-next", name: "Hello HTTP Next", version: "0.4.0", description: nil, block: .updateRequired)]),
            library: [installed, cachedOther,
                      .init(id: "hello-http-legacy", name: "Hello HTTP Legacy", version: "0.0.9", description: nil, local: false)],
            updateVersions: [official.id: official.version],
            account: .init(name: "工作环境", access: .allowed, installedPluginIDs: [official.id, "hello-http-legacy"]))
        let accountReadyApp = DesktopExtensionsCatalog.spec(listing: .loaded([desktopAppItem]), library: [desktopCached],
                                                            account: .init(state: .readyToInstall))
        for dark in [false, true] {
            try shot("extensions-sheet-account" + (dark ? "-dark" : ""),
                     ExtensionsSheet(catalog: empty.extensionsCatalog, preview: accountMixedServices,
                                     applicationPreview: accountReadyApp), model: empty, dark: dark)
        }
        let accountDisallowedServices = ExtensionsSheetSpec.derive(
            listing: .loaded([official,
                              .init(id: "hello-http-new", name: "Hello HTTP New", version: "0.3.0", description: "尚未下载")]),
            library: [installed],
            account: .init(name: "离线环境", access: .disallowed(ExtensionsSheetSpec.networkRequiredHelp),
                           installedPluginIDs: [official.id]))
        let accountBlockedApp = DesktopExtensionsCatalog.spec(
            listing: .loaded([desktopAppItem]), library: [desktopCached],
            account: .init(state: .blocked(reason: DesktopAppUX.binding, help: DesktopAppUX.binding, isError: false)))
        try shot("extensions-sheet-account-disallowed",
                 ExtensionsSheet(catalog: empty.extensionsCatalog, preview: accountDisallowedServices,
                                 applicationPreview: accountBlockedApp), model: empty)
        let accountUnreadableServices = ExtensionsSheetSpec.derive(
            listing: .loaded([official]), library: [installed],
            account: .init(name: "工作环境", access: .unreadable, installedPluginIDs: []))
        let accountInstalledApp = DesktopExtensionsCatalog.spec(
            listing: .loaded([desktopAppItem]), library: [desktopCached],
            account: .init(state: .hasRecord(detail: "版本 1.0.0 · 已装入此环境", isError: false)))
        try shot("extensions-sheet-account-unreadable",
                 ExtensionsSheet(catalog: empty.extensionsCatalog, preview: accountUnreadableServices,
                                 applicationPreview: accountInstalledApp), model: empty)
    }

    private func installSampleIcon(for entry: PluginLibrary.Entry, in paths: CCHPaths, hostEligible: Bool = false) throws -> URL {
        let artifact = try XCTUnwrap(paths.pluginArtifact(entry.sha256))
        let directory = try XCTUnwrap(PluginDirectory.openRoot(paths.root, prepare: false))
            .ensureDirectory(paths.pluginsDir.lastPathComponent, mode: 0o700)
            .ensureDirectory(paths.pluginSHA256Dir.lastPathComponent, mode: 0o755)
        _ = try directory.ensureDirectory(entry.sha256, mode: 0o700)
        let icon = NSImage(size: NSSize(width: 48, height: 48), flipped: false) { rect in
            NSColor(srgbRed: 0.18, green: 0.35, blue: 0.51, alpha: 1).setFill()
            rect.fill()
            (">_" as NSString).draw(at: NSPoint(x: 8, y: 12), withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 24, weight: .semibold),
                .foregroundColor: NSColor.white,
            ])
            return true
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(icon.tiffRepresentation)))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try FileOps.writeAtomically(png, to: artifact.appendingPathComponent("icon.png"), mode: 0o444)
        if hostEligible {
            return try ExtensionsUXFixture.installHostManifest(for: entry, in: paths)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: artifact.path)
        return artifact
    }

    /// The account menu entry and the Overview card in light and dark.
    func testRenderExtensionsShots() throws {
        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        fixed.lastProbe = BackupUXFixture.probe
        let (model, root) = try makeModel(readyBase: true, account: fixed)
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        for dark in [false, true] {
            try shot("account-menu-extensions" + (dark ? "-dark" : ""), MoreMenu(rt: rt).frame(width: 180), model: model, dark: dark)
        }
        // 0 extensions: the card is absent and 概览 is the same as before.
        XCTAssertFalse(ExtensionsCard.isShown(library: model.store.pluginLibrary, settings: rt.plugins.settings, preview: nil))
        try shot("overview-extensions-none", OverviewView(rt: rt), model: model, canvas: CGSize(width: 720, height: 700))

        // Cached globally, but not installed in this account: overview still hides the card.
        let entry = try ExtensionsUXFixture.entry()
        let artifact = try installSampleIcon(for: entry, in: rt.paths, hostEligible: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: artifact.path) }
        var library = PluginLibrary()
        library.plugins = [entry]
        model.store.pluginLibrary = library
        XCTAssertFalse(ExtensionsCard.isShown(library: model.store.pluginLibrary, settings: rt.plugins.settings, preview: nil))
        try shot("overview-extensions-cached-hidden", OverviewView(rt: rt), model: model, canvas: CGSize(width: 720, height: 700))

        // Installed in this account (key present with intent off): live projection reads 未启动.
        var accountSettings = AccountPluginSettings()
        accountSettings.plugins[entry.id] = .init(enabled: false)
        try accountSettings.write(rt.id, in: rt.paths)
        rt.plugins.refreshListeners()
        XCTAssertTrue(ExtensionsCard.isShown(library: model.store.pluginLibrary, settings: rt.plugins.settings, preview: nil))
        let stopped = PluginRowSpec.derive(ExtensionsCard.facts(entry, rt: rt), name: entry.name)
        XCTAssertEqual(stopped.text, "未启动")
        XCTAssertNil(stopped.hostCheckbox)
        for dark in [false, true] {
            try shot("overview-extensions-stopped" + (dark ? "-dark" : ""),
                     OverviewView(rt: rt, extensionsPreview: .rows([(entry.name, stopped)])), model: model,
                     canvas: CGSize(width: 720, height: 760), dark: dark)
            try shot("overview-extensions-running" + (dark ? "-dark" : ""),
                     OverviewView(rt: rt, extensionsPreview: Self.runningCard), model: model,
                     canvas: CGSize(width: 900, height: 700), dark: dark)
        }

    }

    func testRenderExtensionsCardShots() throws {
        let (model, root) = try makeModel(account: fixtureAccount())
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        typealias F = PluginRowSpec.Facts
        let states: [(String, ExtensionsCard.Preview)] = [
            ("运行中", Self.runningCard),
            ("读取中", Self.cardRow(F(phase: .waitingVM, enabled: true, toggleAllowed: true,
                                    hostEligible: true, ownership: nil))),
            ("有记录但无法核实", Self.cardRow(F(phase: .waitingVM, enabled: true, toggleAllowed: true,
                                           ownership: .unknown, hasRestoreRecord: true))),
            ("首次接入中断", Self.cardRow(F(phase: .waitingVM, enabled: true, toggleAllowed: true,
                                        hostEligible: true, ownership: .restorePending))),
            ("已关机", Self.cardRow(F(phase: .waitingVM, enabled: true, toggleAllowed: true, hostEligible: true,
                                    ownership: .verified, runtimeAvailability: .stopped, hasRestoreRecord: true))),
            ("本机转发", Self.cardRow(F(phase: .running, enabled: true, toggleAllowed: true, port: 43125,
                                      ownership: .verified, runtimeAvailability: .forwarding, hasRestoreRecord: true))),
            ("部分变更", Self.cardRow(F(phase: .waitingVM, enabled: true, toggleAllowed: true,
                                      ownership: .partial, hasRestoreRecord: true))),
            ("外部更改", Self.cardRow(F(phase: .waitingVM, enabled: true, toggleAllowed: true,
                                      ownership: .drifted, hasRestoreRecord: true))),
            ("已暂停联网", Self.cardRow(F(phase: .paused, enabled: true, toggleAllowed: true, guestReady: true))),
            ("正在导出备份", Self.cardRow(F(phase: .paused, enabled: true, toggleAllowed: false, exportBanned: true,
                                         gateReason: AccountTxn.Kind.exportBackup.status))),
            ("本机网络", Self.cardRow(F(phase: .notAllowed, enabled: false, toggleAllowed: false, hostDirect: true))),
            ("重启环境后可用", Self.cardRow(F(phase: .restartRequired, enabled: true, toggleAllowed: true))),
            ("可升级旧环境", Self.cardRow(F(phase: .unsupported, enabled: true, toggleAllowed: false, guestReady: true, canAutoUpgrade: true))),
            ("启动失败", Self.cardRow(F(phase: .failed, enabled: true, toggleAllowed: true, failureCode: "spawn_failed"))),
            ("文件校验失败", Self.cardRow(F(phase: .failed, enabled: true, toggleAllowed: true, failureCode: "artifact_mismatch"))),
            ("无法读取已安装的扩展", .unreadable),
        ]
        for dark in [false, true] {
            try shot("extensions-card" + (dark ? "-dark" : ""),
                     ExtensionsCard(rt: rt, preview: Self.activationCard).fixedSize(horizontal: false, vertical: true)
                         .frame(width: 524).padding(16).background(Palette.canvas),
                     model: model, dark: dark)
            try shot("extensions-card-states" + (dark ? "-dark" : ""),
                     VStack(alignment: .leading, spacing: 8) {
                         ForEach(states.indices, id: \.self) { index in
                             Text(states[index].0).font(.system(size: 11)).foregroundStyle(Palette.ink3)
                             ExtensionsCard(rt: rt, preview: states[index].1).fixedSize(horizontal: false, vertical: true)
                         }
                     }
                     .frame(width: 640).padding(16).background(Palette.canvas),
                     model: model, dark: dark)
            // Narrow 480pt card verifies the fixed two-line row layout stays balanced without wrapping jumps.
            try shot("extensions-card-narrow" + (dark ? "-dark" : ""),
                     ExtensionsCard(rt: rt, preview: Self.activationCard).fixedSize(horizontal: false, vertical: true)
                         .frame(width: 480).padding(16).background(Palette.canvas),
                     model: model, dark: dark)
        }
    }

    func testInactiveHostCheckboxDoesNotReserveSpace() throws {
        let (model, root) = try makeModel(account: fixtureAccount())
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        let off = Self.cardRow(.init(phase: .stopped, enabled: false, toggleAllowed: true, hostEligible: true))
        let on = Self.cardRow(.init(phase: .waitingVM, enabled: true, toggleAllowed: true, hostEligible: true))
        for width: CGFloat in [480, 524] {
            let offHeight = fitting(ExtensionsCard(rt: rt, preview: off).frame(width: width), model: model).height
            let onHeight = fitting(ExtensionsCard(rt: rt, preview: on).frame(width: width), model: model).height
            XCTAssertLessThan(offHeight, onHeight)
        }
    }

    func testRenderHostConnectConfirmationShots() throws {
        let (model, root) = try makeModel(account: fixtureAccount())
        defer { dispose(model, root) }
        let paths = model.store.paths
        let entry = try ExtensionsUXFixture.entry()
        let artifact = try installSampleIcon(for: entry, in: paths)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: artifact.path) }
        for (name, dark) in [("host-connect-confirmation", false),
                             ("host-connect-confirmation-dark", true)] {
            let spec = HostConnectConfirmationSpec(pluginName: entry.name, currentAddress: "http://127.0.0.1:3425",
                                                   accountDisplayName: "示例环境")
            let view = HostConnectConfirmationSheet(spec: spec, entry: entry, paths: paths, previewReduceMotion: true,
                                                    onCancel: {}, onConfirm: {})
            let size = fitting(view, model: model)
            XCTAssertEqual(size.width, 356)
            XCTAssertLessThan(size.height, 360)
            try shot(name, view, model: model, dark: dark)
        }
    }

    /// 终端 on a stopped account, the 节点断开 banner and the 中文输入 bar (Issue #150 B2 / B4 / e).
    func testRenderWorkspacePieces() throws {
        var fixed = fixtureAccount(.fixedNode)
        fixed.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                            keychainRef: AccountConfig.keychainRef(for: fixed.id))
        let (model, root) = try makeModel(readyBase: true, account: fixed)
        defer { dispose(model, root) }
        let runtime = try XCTUnwrap(model.selected)
        XCTAssertEqual(runtime.vmState, .stopped)
        try shot("terminal-stopped", TerminalTabView(rt: runtime), model: model, canvas: CGSize(width: 720, height: 420))
        let disconnected = AccountRuntime(config: fixed, store: model.store)
        disconnected.networkError = AccountRuntime.gatewayProbeFailure
        let notices: [NetworkNotice] = [.connecting, .wake, .reconnecting, .failed, .authentication, .dns,
                                        .changed("198.51.100.111", "198.51.100.233"), .flagged("192.0.2.2", "已封禁"),
                                        .settings, .hostOffline, .missingComponent, .retrying, .restart]
        for (index, notice) in notices.enumerated() {
            for dark in [false, true] {
                let key = "network-\(index)-\(dark ? "dark" : "light")"
                try shot(key + "-line", NetworkNoticeContent(rt: disconnected, notice: notice, inCard: false)
                    .frame(width: 660), model: model, dark: dark)
                try shot(key + "-card", Card(label: "网络") {
                    EmptyView()
                } content: {
                    NetworkNoticeContent(rt: disconnected, notice: notice, inCard: true)
                }.frame(width: 340), model: model, dark: dark)
            }
        }
        for dark in [false, true] {
            try shot(dark ? "banner-host-space-dark" : "banner-host-space",
                     HostSpaceBanner(message: "Mac 可用空间仅剩 1.0 GiB，文件可能无法保存。请释放空间。")
                         .frame(width: 720), model: model, dark: dark)
        }
        let running = AccountRuntime(config: fixed, store: model.store)
        running.setVMStateForTesting(.running)
        XCTAssertEqual(running.vmState, .running)
        XCTAssertNil(running.powerControl.restartRefusal, "running account enables gateway restart button")
        try shot("banner-degraded", BrowserDegradedBanner(rt: running).frame(width: 720), model: model)
        try shot("banner-degraded-dark", BrowserDegradedBanner(rt: running).frame(width: 720), model: model, dark: true)

        var highLatency = fixed
        highLatency.lastProbe = .init(ip: "198.51.100.42", location: "东京, 日本", isp: "Example ISP",
                                      latencyMs: 2850, checkedAt: Date())
        let highLatencyRuntime = AccountRuntime(config: highLatency, store: model.store)
        highLatencyRuntime.setVMStateForTesting(.running)
        try shot("node-card-high-latency", NodeCard(rt: highLatencyRuntime, compact: true).frame(width: 420), model: model)

        var flaggedCfg = fixed
        flaggedCfg.lastProbe = .init(ip: "198.51.100.77", location: "东京, 日本", isp: "Example ISP",
                                     latencyMs: 118, checkedAt: Date())
        let flaggedRuntime = AccountRuntime(config: flaggedCfg, store: model.store)
        flaggedRuntime.setVMStateForTesting(.running)
        model.networkPolicyCoordinator.commitFlagExitIP(ip: "198.51.100.77", reason: .banned, sourceEnvName: flaggedCfg.displayName,
                                                        affectedIDs: [], pauseAffected: false)
        try shot("node-card-flagged-exit", NodeCard(rt: flaggedRuntime, compact: true).frame(width: 420), model: model)
        try shot("node-card-flagged-exit-dark", NodeCard(rt: flaggedRuntime, compact: true).frame(width: 420), model: model, dark: true)
        model.unflagExitIP("198.51.100.77")
        let busyPermit = running.beginOperation(.reset)
        XCTAssertNotNil(busyPermit)
        XCTAssertNotNil(running.powerControl.restartRefusal, "busy account disables gateway restart button")
        if let busyPermit { running.finishOperation(busyPermit) }
        running.closeAdmission()
        XCTAssertNotNil(running.powerControl.restartRefusal, "quitting account disables gateway restart button")
        try shot("ime-bar", IMEBar().padding(24).background(Color(hex: 0xFAF9F6)), model: model)

        var pending = fixtureAccount(.fixedNode)
        pending.proxy = .pendingBinding(for: pending.id)
        let (pendingModel, pendingRoot) = try makeModel(readyBase: true, account: pending)
        defer { dispose(pendingModel, pendingRoot) }
        let pendingRuntime = try XCTUnwrap(pendingModel.selected)
        XCTAssertTrue(NodeWizard.needsBinding(pendingRuntime))
        try shot("terminal-pending", TerminalTabView(rt: pendingRuntime), model: pendingModel, canvas: CGSize(width: 720, height: 420))
    }

    func testStartAndLoginAndDesktopOpenBlockedDuringShutdownAndHiddenUpdate() throws {
        var config = fixtureAccount(.hostDirect)
        config.memoryMiB = 6144
        let (model, root) = try makeModel(readyBase: true, account: config)
        defer { dispose(model, root) }
        let rt = try XCTUnwrap(model.selected)
        let loggedOut = ClaudeStatus(loggedIn: false, fetchedAt: .distantPast)
        // 1. Normal shutdown in progress (no exclusive lifecycleRefusal): login button hidden, click does not queue or switch.
        rt.setVMStateForTesting(.stopping)
        XCTAssertNil(rt.lifecycleRefusal)
        let stoppingCard = ClaudeCardSpec.derive(status: loggedOut, vmState: rt.vmState, mode: rt.mode,
                                                 needsBinding: false, loadError: nil)
        XCTAssertFalse(stoppingCard.login)
        model.tab = .overview
        model.loginInTerminal(rt)
        XCTAssertEqual(model.tab, .overview)
        XCTAssertNil(rt.terminal.pendingLaunch)

        // 2. When a usable base already exists, background base update does not block starting/logging in (#341).
        rt.setVMStateForTesting(.stopped)
        model.baseSetup.setStateForTesting(.working(title: "正在下载…", detail: nil, fraction: 0.4))
        model.sheet = nil
        XCTAssertNil(rt.powerControl.startRefusal)
        XCTAssertTrue(rt.overview.isEnabled(.login))
        model.baseSetup.setStateForTesting(.idle)

        // 3. When no usable base exists yet and setup is working (sheet hidden via ×): startRefusal disables login & desktop open.
        let (unreadyModel, unreadyRoot) = try makeModel(readyBase: false, account: config)
        defer { dispose(unreadyModel, unreadyRoot) }
        let unreadyRT = try XCTUnwrap(unreadyModel.selected)
        unreadyRT.setVMStateForTesting(.stopped)
        unreadyModel.baseSetup.setStateForTesting(.working(title: "正在下载…", detail: nil, fraction: 0.4))
        unreadyModel.sheet = nil
        XCTAssertEqual(unreadyRT.powerControl.startRefusal, "正在准备，请稍候")
        XCTAssertFalse(unreadyRT.overview.isEnabled(.login))
        XCTAssertEqual(unreadyRT.overview.disabledReason(.login), "正在准备，请稍候")
        unreadyModel.tab = .overview
        unreadyModel.loginInTerminal(unreadyRT)
        XCTAssertEqual(unreadyModel.tab, .overview)
        XCTAssertNil(unreadyRT.terminal.pendingLaunch)

        // Desktop row also reflects startRefusal when stopped during blocking preparation.
        var desktopFacts = DesktopAppRowSpec.Facts(stopped: true)
        desktopFacts.operation = unreadyRT.powerControl.startRefusal
        let blockedDesktop = DesktopAppRowSpec.derive(desktopFacts)
        XCTAssertEqual(blockedDesktop.open, .disabled)
        XCTAssertEqual(blockedDesktop.text, "正在准备，请稍候")
        unreadyModel.requestDesktopOpen(unreadyRT)
        XCTAssertNil(unreadyModel.dialog)

        // 4. Once preparation finishes, startRefusal clears and login becomes enabled again.
        unreadyModel.baseSetup.setStateForTesting(.idle)
        XCTAssertNil(unreadyRT.powerControl.startRefusal)
        XCTAssertTrue(unreadyRT.overview.isEnabled(.login))
    }

    /// 外观 (#288): 终端配色 in dark appearance and with 自定义 colors, and the preferences row for 自定义.
    func testRenderAppearanceShots() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }
        let runtime = try XCTUnwrap(model.selected)
        try shot("terminal-stopped-dark", TerminalTabView(rt: runtime), model: model, canvas: CGSize(width: 720, height: 420), dark: true)

        model.setTerminalTheme(.custom)
        XCTAssertNil(AppearancePreferenceRows.contrastHint(.initial))
        let low = TerminalCustomColors(background: RGB(0x333333), foreground: RGB(0x555555))
        XCTAssertEqual(AppearancePreferenceRows.contrastHint(low), "对比度偏低")
        model.setTerminalCustomColors(TerminalCustomColors(background: RGB(0xF4ECD8), foreground: RGB(0x3B3228)))
        try shot("terminal-stopped-custom", TerminalTabView(rt: runtime), model: model, canvas: CGSize(width: 720, height: 420), dark: true)
        for dark in [false, true] {
            if dark { model.setTerminalCustomColors(low) }
            let sheet = PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache,
                                         previewUpdate: .availableDefault,
                                         previewCLIStatus: .notInstalled, previewUsage: Self.usageFixture)
            XCTAssertLessThanOrEqual(fitting(sheet, model: model).height, Self.sheetLimit)
            try shot("preferences-appearance-custom" + (dark ? "-dark" : ""), sheet, model: model, dark: dark)
        }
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

    func testSnapshotRenderingPins2xScale() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }
        let canvas = CGSize(width: 240, height: 120)
        let rep = try renderSnapshotBitmap(
            Text("Scale Check").frame(width: canvas.width, height: canvas.height),
            model: model,
            canvas: canvas
        )
        XCTAssertEqual(rep.pixelsWide, Int(canvas.width * Self.snapshotScale))
        XCTAssertEqual(rep.pixelsHigh, Int(canvas.height * Self.snapshotScale))
        XCTAssertEqual(rep.size.width, canvas.width, accuracy: 0.5)
        XCTAssertEqual(rep.size.height, canvas.height, accuracy: 0.5)
    }

    /// Issue #673: a pointer event reached an offscreen page and the capture showed a link's hover fade.
    func testSnapshotHostIgnoresThePointer() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }
        let size = CGSize(width: 160, height: 60)
        let link = Button("浏览扩展") {}.buttonStyle(.ccLink).frame(width: size.width, height: size.height)

        func changesUnderPointer(_ host: NSView) throws -> Bool {
            let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.frame = CGRect(origin: .zero, size: size)
            settle(host)
            let resting = try rgba(renderBitmap(host))
            let area = try XCTUnwrap(host.trackingAreas.first { $0.owner === host })
            host.mouseEntered(with: PointerEnteredEvent(host: host, area: area, point: CGPoint(x: size.width / 2, y: size.height / 2)))
            settle(host, seconds: 0.3)
            return try rgba(renderBitmap(host)) != resting
        }

        XCTAssertTrue(try changesUnderPointer(NSHostingView(rootView: link)), "The event really hovers the link")
        XCTAssertFalse(try changesUnderPointer(host(link, model: model)))
    }

    /// Issue #673: a mismatch keeps both PNGs as they were, whatever made them differ.
    func testMismatchedShotsKeepTheirEvidence() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }

        /// The evidence directory named by the one failure `body` must record.
        func evidence(_ reason: String, _ body: () throws -> Void) throws -> URL {
            var messages: [String] = []
            let options = XCTExpectedFailure.Options()
            options.issueMatcher = { messages.append($0.compactDescription); return true }
            try XCTExpectFailure(reason, options: options, failingBlock: body)
            XCTAssertEqual(messages.count, 1, reason)
            let message = try XCTUnwrap(messages.first)
            XCTAssertTrue(message.contains(reason), message)
            let path = try XCTUnwrap(message.components(separatedBy: "Rendered evidence: ").last)
            let directory = URL(fileURLWithPath: path)
            addTeardownBlock {
                XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path), "\(reason): evidence outlives the test")
                try? FileManager.default.removeItem(at: directory)
            }
            return directory
        }
        func file(_ directory: URL, _ name: String) throws -> Data {
            try Data(contentsOf: directory.appendingPathComponent("\(name).png"))
        }
        func changedPixels(_ directory: URL) throws -> Bool {
            let pixels = try rgba(XCTUnwrap(NSBitmapImageRep(data: file(directory, "diff"))))
            return stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] != 0 }
        }
        func text(_ value: String, width: CGFloat = 120) throws -> NSBitmapImageRep {
            try renderSnapshotBitmap(Text(value).frame(width: width, height: 60), model: model)
        }
        func png(_ rep: NSBitmapImageRep) throws -> Data {
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        }
        /// The same pixels in different bytes: a tEXt chunk before the closing 12-byte IEND.
        /// Encoder options cannot promise that; some Macs ignore `.interlaced`.
        func reencoded(_ png: Data) throws -> Data {
            func bigEndian(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) } }
            let end = png.count - 12
            XCTAssertEqual(png.suffix(8).prefix(4), Data("IEND".utf8))
            let text = Data("Comment\0same pixels".utf8), body = Data("tEXt".utf8) + text
            let crc = body.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
            return png.prefix(end) + bigEndian(text.count) + body + bigEndian(Int(crc)) + png.suffix(12)
        }

        let one = try text("One"), expected = try png(one)
        for (reason, actual, hasDiff, changed) in [
            ("pixels differ", try png(text("Two")), true, true),
            ("only the encoding differs", try reencoded(expected), true, false),
            ("expected 240×120, actual 280×120", try png(text("One", width: 140)), false, false),
        ] {
            XCTAssertNotEqual(actual, expected, reason)
            let directory = try evidence(reason) { try assertSamePNG("evidence-dark", expected: expected, actual: actual) }
            XCTAssertTrue(directory.lastPathComponent.contains("evidence-dark"))
            XCTAssertEqual(try file(directory, "expected"), expected, reason)
            XCTAssertEqual(try file(directory, "actual"), actual, reason)
            XCTAssertEqual(FileManager.default.fileExists(atPath: directory.appendingPathComponent("diff.png").path), hasDiff, reason)
            if hasDiff { XCTAssertEqual(try changedPixels(directory), changed, reason) }
        }

        // Alternate two real renders on every capture, independent of display ticks.
        let two = try text("Two")
        var showOne = false
        var last = Data()
        let directory = try evidence("still changing") {
            last = try png(renderSnapshotBitmap(Text("One").frame(width: 120, height: 60),
                                                model: model, dark: true, name: "changing-dark",
                                                stableWithin: .milliseconds(200)) {
                showOne.toggle()
                return showOne ? one : two
            })
        }
        XCTAssertTrue(directory.lastPathComponent.contains("changing-dark"))
        XCTAssertEqual(try file(directory, "previous"), last)
        XCTAssertNotEqual(try file(directory, "last"), last)
        XCTAssertTrue(try changedPixels(directory))
    }

    func testShotRejectsSolidBlankRender() throws {
        let (model, root) = try makeModel(readyBase: true, account: fixtureAccount())
        defer { dispose(model, root) }
        XCTExpectFailure("a single-color render must fail the blank check") {
            _ = try? shot("blank-check", Color.white.frame(width: 120, height: 60), model: model)
        }
        try shot("text-check", Text("Render Check").frame(width: 120, height: 60), model: model)
    }

    private func renderSnapshotBitmap<V: View>(_ view: V, model: AppModel, canvas: CGSize? = nil,
                                               dark: Bool = false, name: String = "snapshot",
                                               stableWithin limit: Duration? = nil,
                                               captureFrame: (() -> NSBitmapImageRep)? = nil) throws -> NSBitmapImageRep {
        let host = host(view, model: model, dark: dark, displayScale: Self.snapshotScale)
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        let size = canvas ?? host.fittingSize
        // Use an offscreen window so AppKit lays out layers and text fields consistently, then cache
        // into an explicit 2x bitmap rep so 1x displays never downscale generated snapshots.
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = appearance
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        // Let SwiftUI settle (onAppear, disclosure state) before drawing.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()

        func capture() throws -> NSBitmapImageRep {
            if let captureFrame { return captureFrame() }
            let rep = try Self.makeSnapshotBitmapRep(for: host.bounds, scale: Self.snapshotScale)
            appearance.performAsCurrentDrawingAppearance {
                host.cacheDisplay(in: host.bounds, to: rep)
            }
            return rep
        }
        var rep = try capture()
        if let limit {
            let deadline = ContinuousClock.now.advanced(by: limit)
            while true {
                settle(host)
                let next = try capture()
                if try rgba(next) == rgba(rep) { break }
                if ContinuousClock.now >= deadline {
                    let evidence = try keepEvidence(name, ("previous", XCTUnwrap(rep.representation(using: .png, properties: [:]))),
                                                    ("last", XCTUnwrap(next.representation(using: .png, properties: [:]))))
                    XCTFail("\(name): still changing after \(limit). \(evidence)")
                    break
                }
                rep = next
            }
        }
        XCTAssertEqual(rep.pixelsWide, max(1, Int((host.bounds.width * Self.snapshotScale).rounded(.up))), name)
        XCTAssertEqual(rep.pixelsHigh, max(1, Int((host.bounds.height * Self.snapshotScale).rounded(.up))), name)
        return rep
    }

    /// Renders at a fixed 2x backing scale in the light (aqua) or dark (darkAqua) appearance,
    /// independent of the host display's scale factor, and checks the result is a real drawing:
    /// non-zero pixel dimensions and not a single solid color. The PNG is written only to a
    /// temporary directory that is removed when the test finishes.
    @discardableResult
    private func shot<V: View>(_ name: String, _ view: V, model: AppModel, canvas: CGSize? = nil,
                               dark: Bool = false, stableWithin limit: Duration? = nil) throws -> Data {
        let rep = try renderSnapshotBitmap(view, model: model, canvas: canvas, dark: dark, name: name, stableWithin: limit)
        XCTAssertGreaterThan(rep.pixelsWide, 0, name)
        XCTAssertGreaterThan(rep.pixelsHigh, 0, name)
        let pixels = try rgba(rep)
        let first = pixels.prefix(4)
        let solid = stride(from: 0, to: pixels.count, by: 4).allSatisfy { pixels[$0..<$0 + 4] == first }
        XCTAssertFalse(solid, "\(name): rendered a blank, single-color bitmap")
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: png), name)
        XCTAssertEqual(decoded.pixelsWide, rep.pixelsWide, name)
        XCTAssertEqual(decoded.pixelsHigh, rep.pixelsHigh, name)
        try png.write(to: try scratchShotsDir().appendingPathComponent("\(name).png"), options: .atomic)
        return png
    }

    private func scratchShotsDir() throws -> URL {
        if let shotsDir { return shotsDir }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cchux-shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        shotsDir = directory
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// Fails unless the PNGs are byte for byte the same, and keeps both when they are not.
    private func assertSamePNG(_ name: String, expected: Data, actual: Data) throws {
        guard actual != expected else { return }
        let evidence = try keepEvidence(name, ("expected", expected), ("actual", actual))
        XCTAssertEqual(actual, expected, "\(name): \(evidence)")
    }

    /// Writes both PNGs untouched, then a diff when their sizes match. The directory outlives the test.
    private func keepEvidence(_ name: String, _ first: (label: String, png: Data), _ second: (label: String, png: Data)) throws -> String {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("cchux-shot-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        for (label, png) in [first, second] {
            try png.write(to: output.appendingPathComponent("\(label).png"), options: .atomic)
        }
        let a = try XCTUnwrap(NSBitmapImageRep(data: first.png), name), b = try XCTUnwrap(NSBitmapImageRep(data: second.png), name)
        let reason: String
        if a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh {
            let (count, mask) = try pixelDiff(a, b)
            try XCTUnwrap(mask.representation(using: .png, properties: [:]))
                .write(to: output.appendingPathComponent("diff.png"), options: .atomic)
            reason = count == 0 ? "same pixels, only the encoding differs" : "\(count) of \(a.pixelsWide * a.pixelsHigh) pixels differ"
        } else {
            reason = "\(first.label) \(a.pixelsWide)×\(a.pixelsHigh), \(second.label) \(b.pixelsWide)×\(b.pixelsHigh)"
        }
        return "\(reason). Rendered evidence: \(output.path)"
    }

    /// The changed pixels of two bitmaps of the same size, red on black.
    private func pixelDiff(_ baseline: NSBitmapImageRep, _ actual: NSBitmapImageRep) throws -> (count: Int, mask: NSBitmapImageRep) {
        let width = actual.pixelsWide, height = actual.pixelsHigh
        let expected = try rgba(baseline), rendered = try rgba(actual)
        let mask = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 4,
                                                  bitsPerPixel: 32))
        let bytes = try XCTUnwrap(mask.bitmapData)
        var differences = 0
        for pixel in stride(from: 0, to: expected.count, by: 4) {
            let changed = expected[pixel..<pixel + 4] != rendered[pixel..<pixel + 4]
            bytes[pixel] = changed ? 255 : 0
            bytes[pixel + 1] = 0
            bytes[pixel + 2] = 0
            bytes[pixel + 3] = 255
            if changed { differences += 1 }
        }
        return (differences, mask)
    }

    private func compareShot(_ name: String, baseline: NSBitmapImageRep, renderedPNG: Data) throws {
        let actual = try XCTUnwrap(NSBitmapImageRep(data: renderedPNG), name)
        let width = actual.pixelsWide, height = actual.pixelsHigh
        let sameSize = baseline.pixelsWide == width && baseline.pixelsHigh == height
        var differences = 0
        var diff: NSBitmapImageRep?
        if sameSize {
            let (count, mask) = try pixelDiff(baseline, actual)
            if count == 0 {
                print("\(name): 0 of \(width * height) pixels differ")
                return
            }
            (differences, diff) = (count, mask)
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

/// A snapshot shows the page at rest. A pointer event reaching the offscreen host starts a hover fade,
/// and the capture then lands on one of its frames (#673).
private final class SnapshotHostingView: NSHostingView<AnyView> {
    override func mouseEntered(with event: NSEvent) {}
    override func mouseMoved(with event: NSEvent) {}
}

/// `NSEvent.enterExitEvent` carries no tracking area, and NSHostingView ignores such an event.
private final class PointerEnteredEvent: NSEvent {
    private let host: NSView
    private let area: NSTrackingArea
    private let point: CGPoint

    init(host: NSView, area: NSTrackingArea, point: CGPoint) {
        (self.host, self.area, self.point) = (host, area, point)
        super.init()
    }

    required init?(coder: NSCoder) { nil }

    override var type: NSEvent.EventType { .mouseEntered }
    override var window: NSWindow? { host.window }
    override var windowNumber: Int { host.window?.windowNumber ?? 0 }
    override var trackingArea: NSTrackingArea? { area }
    override var locationInWindow: NSPoint { point }
    override var timestamp: TimeInterval { ProcessInfo.processInfo.systemUptime }
    override var modifierFlags: NSEvent.ModifierFlags { [] }
}

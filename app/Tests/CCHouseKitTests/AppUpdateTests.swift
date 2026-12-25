import AppKit
import CCHCore
import Combine
import Foundation
import XCTest
@testable import CCHouseKit

@MainActor
private final class StubAppUpdater: AppUpdating {
    var availability: AppUpdateAvailability
    var canCheckForUpdates: Bool {
        didSet { subject.send() }
    }
    var automaticallyChecksForUpdates: Bool {
        didSet { subject.send() }
    }
    var automaticallyDownloadsUpdates: Bool {
        didSet { subject.send() }
    }
    var pendingReminderVersion: String? {
        didSet { subject.send() }
    }
    var deferredStatusMessage: String? {
        didSet { subject.send() }
    }
    var lastDownloadFailure: AppUpdateDownloadFailure? {
        didSet { subject.send() }
    }

    private(set) var startCount = 0
    private(set) var checkCount = 0
    private(set) var openReminderCount = 0
    private(set) var openReleasePageCount = 0
    private(set) var openDownloadPageCount = 0
    private let subject = PassthroughSubject<Void, Never>()
    var stateDidChange: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }

    init(availability: AppUpdateAvailability = .available,
         canCheckForUpdates: Bool = true,
         automaticallyChecksForUpdates: Bool = true,
         automaticallyDownloadsUpdates: Bool = false,
         pendingReminderVersion: String? = nil,
         deferredStatusMessage: String? = nil,
         lastDownloadFailure: AppUpdateDownloadFailure? = nil) {
        self.availability = availability
        self.canCheckForUpdates = canCheckForUpdates
        self.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        self.automaticallyDownloadsUpdates = automaticallyDownloadsUpdates
        self.pendingReminderVersion = pendingReminderVersion
        self.deferredStatusMessage = deferredStatusMessage
        self.lastDownloadFailure = lastDownloadFailure
    }

    func startIfEligible(host: AppUpdaterHost) { startCount += 1 }
    func checkForUpdates() { checkCount += 1 }
    func openPendingReminder() { openReminderCount += 1 }
    func openReleasePage() { openReleasePageCount += 1 }
    func openDownloadPage() { openDownloadPageCount += 1 }
}

final class AppUpdateTests: XCTestCase {
    private var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - Non-production / isolation startup suppression gate (N1 + S2)

    func testProductionEnvironmentAllowsUpdaterStartup() {
        let defaultRoot = URL(fileURLWithPath: "/Users/example/Library/Application Support/cchouse", isDirectory: true)
        let env = AppUpdateEnvironment(
            devBuild: false,
            bundleIdentifier: AppUpdateEnvironment.productionBundleID,
            environment: [:],
            defaultDataRoot: defaultRoot,
            bundlePath: "/Applications/cchouse.app",
            isReadOnlyVolume: false
        )
        XCTAssertEqual(env.suppressions(), [])
        XCTAssertEqual(env.availability(), .available)
        XCTAssertTrue(env.availability().isAvailable)
    }

    func testNonProductionBundleWhitelistBlocksBareExecutablesAndForeignBundles() {
        let defaultRoot = URL(fileURLWithPath: "/Users/example/Library/Application Support/cchouse", isDirectory: true)
        let cases: [(String, String?, String)] = [
            ("swift-run-bare", nil, "/tmp/build/arm64-apple-macosx/debug"),
            ("bare-binary-with-id", AppUpdateEnvironment.productionBundleID, "/usr/local/bin/cchouse"),
            ("foreign-app-id", "com.example.other", "/Applications/Other.app"),
            ("empty-id", "", "/Applications/cchouse.app"),
        ]
        for (label, bundleID, path) in cases {
            let env = AppUpdateEnvironment(
                devBuild: false,
                bundleIdentifier: bundleID,
                environment: [:],
                defaultDataRoot: defaultRoot,
                bundlePath: path,
                isReadOnlyVolume: false
            )
            XCTAssertEqual(env.suppressions(), [.nonProductionBundle], label)
            XCTAssertEqual(env.availability(), .unavailable(.nonProductionBundle), label)
        }
    }

    func testFiveSuppressionGatesIndividuallyBlockStartup() {
        let defaultRoot = URL(fileURLWithPath: "/Users/example/Library/Application Support/cchouse", isDirectory: true)

        // 1. Dev build (com.cchouse.app.dev)
        let dev = AppUpdateEnvironment(
            devBuild: true,
            bundleIdentifier: DevBuild.bundleID,
            environment: [:],
            defaultDataRoot: defaultRoot,
            bundlePath: "/Applications/cchouse-dev.app",
            isReadOnlyVolume: false
        )
        XCTAssertEqual(dev.suppressions(), [.devBuild])
        XCTAssertEqual(dev.availability(), .unavailable(.devBuild))
        XCTAssertEqual(AppUpdateSuppression.devBuild.notice, "开发版不检查更新")

        // 2. CCH_BACKGROUND=1 (even without CCHOUSE_HOME)
        let bg = AppUpdateEnvironment(
            devBuild: false,
            bundleIdentifier: AppUpdateEnvironment.productionBundleID,
            environment: ["CCH_BACKGROUND": "1"],
            defaultDataRoot: defaultRoot,
            bundlePath: "/Applications/cchouse.app",
            isReadOnlyVolume: false
        )
        XCTAssertEqual(bg.suppressions(), [.backgroundMode])
        XCTAssertEqual(bg.availability(), .unavailable(.backgroundMode))

        // 3. Non-default CCHOUSE_HOME
        let customHome = AppUpdateEnvironment(
            devBuild: false,
            bundleIdentifier: AppUpdateEnvironment.productionBundleID,
            environment: ["CCHOUSE_HOME": "/tmp/cchouse-smoke"],
            defaultDataRoot: defaultRoot,
            bundlePath: "/Applications/cchouse.app",
            isReadOnlyVolume: false
        )
        XCTAssertEqual(customHome.suppressions(), [.customDataRoot])
        XCTAssertEqual(customHome.availability(), .unavailable(.customDataRoot))

        // 4. UI preview mode (CCH_UI_PREVIEW=1)
        let preview = AppUpdateEnvironment(
            devBuild: false,
            bundleIdentifier: AppUpdateEnvironment.productionBundleID,
            environment: ["CCH_UI_PREVIEW": "1"],
            defaultDataRoot: defaultRoot,
            bundlePath: "/Applications/cchouse.app",
            isReadOnlyVolume: false
        )
        XCTAssertEqual(preview.suppressions(), [.uiPreview])
        XCTAssertEqual(preview.availability(), .unavailable(.uiPreview))

        // 5a. Read-only volume (e.g. running straight from a mounted DMG)
        let readOnly = AppUpdateEnvironment(
            devBuild: false,
            bundleIdentifier: AppUpdateEnvironment.productionBundleID,
            environment: [:],
            defaultDataRoot: defaultRoot,
            bundlePath: "/Volumes/cchouse/cchouse.app",
            isReadOnlyVolume: true
        )
        XCTAssertEqual(readOnly.suppressions(), [.readOnlyOrTranslocated])
        XCTAssertEqual(readOnly.availability(), .unavailable(.readOnlyOrTranslocated))

        // 5b. App Translocation path
        let translocated = AppUpdateEnvironment(
            devBuild: false,
            bundleIdentifier: AppUpdateEnvironment.productionBundleID,
            environment: [:],
            defaultDataRoot: defaultRoot,
            bundlePath: "/private/var/folders/xx/yy/T/AppTranslocation/12345678-ABCD/d/cchouse.app",
            isReadOnlyVolume: false
        )
        XCTAssertEqual(translocated.suppressions(), [.readOnlyOrTranslocated])
        XCTAssertEqual(translocated.availability(), .unavailable(.readOnlyOrTranslocated))
    }

    func testDefaultCCHOUSEHomeValueDoesNotTriggerCustomRootSuppression() {
        let defaultRoot = CCHPaths.defaultRoot()
        for value in ["", defaultRoot.path, defaultRoot.path + "/"] {
            let env = AppUpdateEnvironment(
                devBuild: false,
                bundleIdentifier: AppUpdateEnvironment.productionBundleID,
                environment: ["CCHOUSE_HOME": value],
                defaultDataRoot: defaultRoot,
                bundlePath: "/Applications/cchouse.app",
                isReadOnlyVolume: false
            )
            XCTAssertEqual(env.suppressions(), [], "value=\(value)")
            XCTAssertEqual(env.availability(), .available, "value=\(value)")
        }
    }

    func testMultipleSuppressionsAllReportedInDeterministicOrder() {
        let env = AppUpdateEnvironment(
            devBuild: true,
            bundleIdentifier: DevBuild.bundleID,
            environment: [
                "CCH_BACKGROUND": "1",
                "CCHOUSE_HOME": "/tmp/isolated",
                "CCH_UI_PREVIEW": "1",
            ],
            defaultDataRoot: URL(fileURLWithPath: "/Users/example/Library/Application Support/cchouse", isDirectory: true),
            bundlePath: "/private/var/folders/x/AppTranslocation/abc/d/cchouse.app",
            isReadOnlyVolume: true
        )
        XCTAssertEqual(env.suppressions(), [
            .devBuild,
            .backgroundMode,
            .customDataRoot,
            .uiPreview,
            .readOnlyOrTranslocated,
        ])
        XCTAssertEqual(env.availability(), .unavailable(.devBuild))
    }

    // MARK: - Relaunch gate pure decisions (R1.4 #8)

    func testRelaunchGateAllowsImmediatelyWhenIdleAndNoRunningAccounts() {
        let decision = AppUpdateRelaunchGate.evaluate(AppUpdateActivitySnapshot())
        XCTAssertEqual(decision, .allowNow)
    }

    func testRelaunchGateAsksToShutDownRunningAccountsWhenIdle() {
        let decision = AppUpdateRelaunchGate.evaluate(AppUpdateActivitySnapshot(runningAccountCount: 3))
        XCTAssertEqual(decision, .confirmShutdown(runningCount: 3))
        XCTAssertEqual(AppUpdateRelaunchGate.shutdownConfirmationMessage(runningCount: 3),
                       "将安全关闭 3 个环境后更新，请先保存工作。")
    }

    func testRelaunchGateDefersEveryActiveTaskEvenWhenAccountsAreRunning() {
        let cases: [(String, AppUpdateActivitySnapshot, String)] = [
            ("accountOperation", .init(accountOperation: "导出备份", runningAccountCount: 2), "导出备份"),
            ("accountUpgrading", .init(accountUpgrading: true, runningAccountCount: 1), "升级环境"),
            ("baseSetupWorking", .init(baseSetupWorking: true, runningAccountCount: 0), "准备系统组件"),
            ("claudeCacheWorking", .init(claudeCacheWorking: true, runningAccountCount: 0), "下载 Claude Code"),
            ("backupUpload", .init(backupTransferActivity: "上传备份链接", runningAccountCount: 1), "上传备份链接"),
            ("backupDownload", .init(backupTransferActivity: "下载备份链接", runningAccountCount: 0), "下载备份链接"),
            ("desktopInstall", .init(desktopAppActivity: "安装桌面应用", runningAccountCount: 1), "安装桌面应用"),
            ("desktopUpdate", .init(desktopAppActivity: "更新桌面应用", runningAccountCount: 1), "更新桌面应用"),
            ("desktopRemove", .init(desktopAppActivity: "移除桌面应用", runningAccountCount: 0), "移除桌面应用"),
            ("pluginInstall", .init(pluginActivity: "安装扩展", runningAccountCount: 1), "安装扩展"),
        ]
        for (label, snapshot, expectedReason) in cases {
            XCTAssertEqual(AppUpdateRelaunchGate.evaluate(snapshot), .deferUntilIdle(reason: expectedReason), label)
            XCTAssertEqual(AppUpdateRelaunchGate.deferredMessage(reason: expectedReason),
                           "正在\(expectedReason)，完成后自动更新", label)
        }
    }

    // MARK: - Relaunch coordinator transitions

    @MainActor
    func testCoordinatorAllowsNowAndPreparesForTerminationImmediately() {
        var prepared = 0
        var installed = 0
        let coordinator = AppUpdateRelaunchCoordinator(
            activitySnapshot: { AppUpdateActivitySnapshot() },
            prepareForTermination: { prepared += 1 },
            confirmShutdown: { _, _ in XCTFail("should not confirm when idle") },
            showNotice: { _ in XCTFail("should not show deferred notice when idle") }
        )

        let postponed = coordinator.shouldPostponeRelaunch(version: "0.1.32") { installed += 1 }
        XCTAssertFalse(postponed)
        XCTAssertEqual(prepared, 1)
        XCTAssertEqual(installed, 0, "Sparkle invokes install immediately when delegate returns false")
        XCTAssertEqual(coordinator.state, .idle)
    }

    @MainActor
    func testCoordinatorDefersUntilIdleThenProceedsAutomaticallyWhenZeroRunning() {
        var snapshot = AppUpdateActivitySnapshot(backupTransferActivity: "上传备份链接", runningAccountCount: 0)
        var prepared = 0
        var installed = 0
        var notices: [String] = []
        let changeSubject = PassthroughSubject<Void, Never>()

        let coordinator = AppUpdateRelaunchCoordinator(
            activitySnapshot: { snapshot },
            prepareForTermination: { prepared += 1 },
            confirmShutdown: { _, _ in XCTFail("no running accounts to confirm") },
            showNotice: { notices.append($0) },
            observeActivityChanges: { handler in changeSubject.sink { handler() } }
        )

        let postponed = coordinator.shouldPostponeRelaunch(version: "0.1.32") { installed += 1 }
        XCTAssertTrue(postponed)
        XCTAssertEqual(coordinator.state, .waitingForIdle(version: "0.1.32", reason: "上传备份链接"))
        XCTAssertEqual(coordinator.deferredStatusMessage, "正在上传备份链接，完成后自动更新")
        XCTAssertEqual(notices, ["正在上传备份链接，完成后自动更新"])
        XCTAssertEqual(prepared, 0)
        XCTAssertEqual(installed, 0)

        // Still busy with another task: updates reason and stays deferred.
        snapshot.backupTransferActivity = nil
        snapshot.claudeCacheWorking = true
        changeSubject.send()
        XCTAssertEqual(coordinator.state, .waitingForIdle(version: "0.1.32", reason: "下载 Claude Code"))
        XCTAssertEqual(installed, 0)

        // All active tasks complete: prepares for termination and invokes Sparkle's block automatically.
        snapshot.claudeCacheWorking = false
        changeSubject.send()
        XCTAssertEqual(prepared, 1)
        XCTAssertEqual(installed, 1)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertNil(coordinator.deferredStatusMessage)
    }

    @MainActor
    func testCoordinatorDefersUntilIdleThenConfirmsWhenRunningAccountsRemain() {
        var snapshot = AppUpdateActivitySnapshot(baseSetupWorking: true, runningAccountCount: 2)
        var prepared = 0
        var installed = 0
        var confirmCallback: ((Bool) -> Void)?
        var confirmedCount: Int?
        let changeSubject = PassthroughSubject<Void, Never>()

        let coordinator = AppUpdateRelaunchCoordinator(
            activitySnapshot: { snapshot },
            prepareForTermination: { prepared += 1 },
            confirmShutdown: { count, cb in confirmedCount = count; confirmCallback = cb },
            showNotice: { _ in },
            observeActivityChanges: { handler in changeSubject.sink { handler() } }
        )

        XCTAssertTrue(coordinator.shouldPostponeRelaunch(version: "0.1.32") { installed += 1 })
        snapshot.baseSetupWorking = false
        changeSubject.send()

        XCTAssertEqual(confirmedCount, 2)
        XCTAssertEqual(coordinator.state, .confirmingShutdown(version: "0.1.32", runningCount: 2))
        XCTAssertEqual(installed, 0)

        confirmCallback?(true)
        XCTAssertEqual(prepared, 1)
        XCTAssertEqual(installed, 1)
        XCTAssertEqual(coordinator.state, .idle)
    }

    @MainActor
    func testCoordinatorConfirmShutdownLaterKeepsAppAliveAndAllowsResuming() {
        var snapshot = AppUpdateActivitySnapshot(runningAccountCount: 1)
        var prepared = 0
        var installed = 0
        var confirmCallbacks: [(Int, (Bool) -> Void)] = []

        let coordinator = AppUpdateRelaunchCoordinator(
            activitySnapshot: { snapshot },
            prepareForTermination: { prepared += 1 },
            confirmShutdown: { count, cb in confirmCallbacks.append((count, cb)) },
            showNotice: { _ in }
        )

        XCTAssertTrue(coordinator.shouldPostponeRelaunch(version: "0.1.32") { installed += 1 })
        XCTAssertEqual(confirmCallbacks.count, 1)
        XCTAssertEqual(confirmCallbacks[0].0, 1)

        // User chooses 「稍后」: does NOT quit, exposes postponed reminder version.
        confirmCallbacks[0].1(false)
        XCTAssertEqual(prepared, 0)
        XCTAssertEqual(installed, 0)
        XCTAssertEqual(coordinator.state, .postponedByUser(version: "0.1.32"))
        XCTAssertEqual(coordinator.postponedReminderVersion, "0.1.32")
        XCTAssertTrue(coordinator.hasPendingRelaunch)

        // Later the user stops all accounts and clicks 「查看更新」 / 「检查更新」: proceeds immediately.
        snapshot.runningAccountCount = 0
        XCTAssertTrue(coordinator.resumePendingRelaunchIfAny())
        XCTAssertEqual(prepared, 1)
        XCTAssertEqual(installed, 1)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertNil(coordinator.postponedReminderVersion)
    }

    @MainActor
    func testCoordinatorConfirmShutdownReDefersIfNewWorkStartedBeforeUserClickedAccept() {
        var snapshot = AppUpdateActivitySnapshot(runningAccountCount: 1)
        var installed = 0
        var confirmCallback: ((Bool) -> Void)?
        var notices: [String] = []

        let coordinator = AppUpdateRelaunchCoordinator(
            activitySnapshot: { snapshot },
            prepareForTermination: {},
            confirmShutdown: { _, cb in confirmCallback = cb },
            showNotice: { notices.append($0) }
        )

        XCTAssertTrue(coordinator.shouldPostponeRelaunch(version: "0.1.32") { installed += 1 })
        // A backup starts before the user confirms shutdown.
        snapshot.accountOperation = "导出备份"
        confirmCallback?(true)

        XCTAssertEqual(installed, 0)
        XCTAssertEqual(coordinator.state, .waitingForIdle(version: "0.1.32", reason: "导出备份"))
        XCTAssertEqual(notices, ["正在导出备份，完成后自动更新"])
    }

    // MARK: - Gentle reminder policy

    func testGentleReminderPolicyOnlyAllowsImmediateDriverAlertWhenForegroundAndVisible() {
        XCTAssertFalse(AppUpdateGentleReminderPolicy.shouldShowScheduledUpdateImmediately(
            appIsActive: false, hasVisibleWindow: true, hasBlockingModal: false, immediateFocus: true
        ))
        XCTAssertFalse(AppUpdateGentleReminderPolicy.shouldShowScheduledUpdateImmediately(
            appIsActive: true, hasVisibleWindow: false, hasBlockingModal: false, immediateFocus: true
        ))
        XCTAssertFalse(AppUpdateGentleReminderPolicy.shouldShowScheduledUpdateImmediately(
            appIsActive: true, hasVisibleWindow: true, hasBlockingModal: true, immediateFocus: true
        ))
        XCTAssertFalse(AppUpdateGentleReminderPolicy.shouldShowScheduledUpdateImmediately(
            appIsActive: true, hasVisibleWindow: true, hasBlockingModal: false, immediateFocus: false
        ))
        XCTAssertTrue(AppUpdateGentleReminderPolicy.shouldShowScheduledUpdateImmediately(
            appIsActive: true, hasVisibleWindow: true, hasBlockingModal: false, immediateFocus: true
        ))
    }

    // MARK: - Sheet dismissal on termination (U6 / R1.4 #8 ③)

    @MainActor
    func testDismissAttachedSheetsUnwindsNestedSheets() {
        _ = NSApplication.shared
        let main = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 220),
                            styleMask: [.titled], backing: .buffered, defer: false)
        let outer = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 140),
                             styleMask: [.titled], backing: .buffered, defer: false)
        let inner = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 100),
                             styleMask: [.titled], backing: .buffered, defer: false)
        main.isReleasedWhenClosed = false
        outer.isReleasedWhenClosed = false
        inner.isReleasedWhenClosed = false
        defer { inner.close(); outer.close(); main.close() }

        main.beginSheet(outer)
        outer.beginSheet(inner)
        XCTAssertTrue(main.attachedSheet === outer)
        XCTAssertTrue(outer.attachedSheet === inner)

        AppDelegate.dismissAttachedSheets(on: main)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(outer.attachedSheet)
        XCTAssertNil(main.attachedSheet)
    }

    // MARK: - Main menu & status bar integration

    @MainActor
    func testMainMenuCheckUpdatesCallsUpdaterDirectlyWithoutOpeningPreferences() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-upd-menu-\(UUID().uuidString)")
        try DataLayout.prepare(root)
        let updater = StubAppUpdater(availability: .available, canCheckForUpdates: true)
        let model = try AppModel(paths: CCHPaths(root: root), updater: updater)
        defer {
            model.shutdownControl()
            try? FileManager.default.removeItem(at: root)
        }
        let delegate = AppDelegate(model: model) { _ in }
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "检查更新…", action: NSSelectorFromString("checkUpdates"), keyEquivalent: "")
        item.target = delegate

        menu.update()
        XCTAssertTrue(item.isEnabled)
        _ = delegate.perform(item.action!)
        XCTAssertEqual(updater.checkCount, 1)
        XCTAssertNil(model.sheet, "main menu 检查更新… must not open Preferences first")

        updater.canCheckForUpdates = false
        menu.update()
        XCTAssertFalse(item.isEnabled)
        _ = delegate.perform(item.action!)
        XCTAssertEqual(updater.checkCount, 1)
    }

    @MainActor
    func testStatusMenuAppendsGentleReminderAtBottomOnlyWhenPresent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-upd-status-\(UUID().uuidString)")
        try DataLayout.prepare(root)
        let updater = StubAppUpdater(availability: .available, pendingReminderVersion: nil)
        let model = try AppModel(paths: CCHPaths(root: root), updater: updater)
        defer {
            model.shutdownControl()
            try? FileManager.default.removeItem(at: root)
        }
        let delegate = AppDelegate(model: model) { _ in }
        let status = NSMenu()

        delegate.menuNeedsUpdate(status)
        XCTAssertEqual(status.items.last?.title, "退出 cchouse")

        updater.pendingReminderVersion = "0.1.32"
        delegate.menuNeedsUpdate(status)
        let reminderItem = try XCTUnwrap(status.items.last)
        XCTAssertEqual(reminderItem.title, "有新版本 0.1.32…")
        XCTAssertTrue(status.items[status.items.count - 2].isSeparatorItem)
        status.update()
        XCTAssertTrue(reminderItem.isEnabled)
        _ = delegate.perform(try XCTUnwrap(reminderItem.action))
        XCTAssertEqual(updater.openReminderCount, 1)

        updater.pendingReminderVersion = nil
        delegate.menuNeedsUpdate(status)
        XCTAssertEqual(status.items.last?.title, "退出 cchouse")
    }

    @MainActor
    func testAppModelActivitySnapshotReflectsBackupTransfers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-upd-snap-\(UUID().uuidString)")
        try DataLayout.prepare(root)
        let model = try AppModel(paths: CCHPaths(root: root))
        defer {
            model.shutdownControl()
            try? FileManager.default.removeItem(at: root)
        }

        XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot()), .allowNow)

        let upload = model.beginBackupTransfer(.uploading)
        XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot()),
                       .deferUntilIdle(reason: "上传备份链接"))
        model.endBackupTransfer(upload)
        XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot()), .allowNow)

        let download = model.beginBackupTransfer(.downloading)
        XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot()),
                       .deferUntilIdle(reason: "下载备份链接"))
        model.endBackupTransfer(download)
        XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot()), .allowNow)
    }

    @MainActor
    func testAppModelActivitySnapshotCoversOperationsDesktopAppsPluginsAndRunningVMs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-upd-act-\(UUID().uuidString)")
        try DataLayout.prepare(root)
        let model = try AppModel(paths: CCHPaths(root: root))
        defer {
            model.shutdownControl()
            try? FileManager.default.removeItem(at: root)
        }
        let id = try XCTUnwrap(AccountID("cc01"))
        try FileManager.default.createDirectory(at: model.store.paths.accountDir(id), withIntermediateDirectories: true)
        let config = try model.store.save(AccountConfig(
            id: id, displayName: "工作号", macAddress: "02:11:22:33:44:55",
            cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
            createdAt: Date(), machineIdB64: "AAAA"
        ))
        let rt = model.added(config)
        XCTAssertFalse(rt.isUpgrading)

        // 1. Account operation
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        XCTAssertEqual(model.updateActivitySnapshot().accountOperation, "导出备份")
        XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot()),
                       .deferUntilIdle(reason: "导出备份"))
        rt.finishOperation(permit)

        // 2. Plugin edit
        let pluginPermit = try XCTUnwrap(rt.beginPluginEdit("demo-plugin"))
        XCTAssertEqual(model.updateActivitySnapshot().pluginActivity, "配置扩展")
        XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot()),
                       .deferUntilIdle(reason: "配置扩展"))
        rt.finishPluginEdit(pluginPermit)

        // 3. Desktop app install / upgrade vs non-blocking open
        let key = ObjectIdentifier(rt)
        model.desktopActions[key] = DesktopAppAction(work: .installing)
        XCTAssertEqual(model.updateActivitySnapshot().desktopAppActivity, "安装桌面应用")
        XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot()),
                       .deferUntilIdle(reason: "安装桌面应用"))

        model.desktopActions[key] = DesktopAppAction(work: .upgrading)
        XCTAssertEqual(model.updateActivitySnapshot().desktopAppActivity, "更新桌面应用")
        XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot()),
                       .deferUntilIdle(reason: "更新桌面应用"))

        model.desktopActions[key] = DesktopAppAction(work: .opening)
        XCTAssertNil(model.updateActivitySnapshot().desktopAppActivity)
        model.desktopActions[key] = nil

        // 4. Running / starting account triggers shutdown confirmation
        _ = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        defer { rt.teardown(error: nil) }
        XCTAssertEqual(model.updateActivitySnapshot().runningAccountCount, 1)
        XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot()),
                       .confirmShutdown(runningCount: 1))
    }

    @MainActor
    func testCoordinatorWaitingForIdleDefersShutdownConfirmationToGentleReminderWhenInBackground() {
        var snapshot = AppUpdateActivitySnapshot(baseSetupWorking: true, runningAccountCount: 2)
        var appIsActive = false
        var prepared = 0
        var installed = 0
        var confirmCalls: [(Int, (Bool) -> Void)] = []
        let changeSubject = PassthroughSubject<Void, Never>()

        let coordinator = AppUpdateRelaunchCoordinator(
            activitySnapshot: { snapshot },
            prepareForTermination: { prepared += 1 },
            confirmShutdown: { count, cb in confirmCalls.append((count, cb)) },
            showNotice: { _ in },
            isAppActive: { appIsActive },
            observeActivityChanges: { handler in changeSubject.sink { handler() } }
        )

        XCTAssertTrue(coordinator.shouldPostponeRelaunch(version: "0.1.32") { installed += 1 })
        XCTAssertEqual(coordinator.state, .waitingForIdle(version: "0.1.32", reason: "准备系统组件"))

        // Active work ends while App is in the background: must NOT steal focus with an alert.
        snapshot.baseSetupWorking = false
        changeSubject.send()
        XCTAssertTrue(confirmCalls.isEmpty, "must not pop shutdown alert while app is inactive")
        XCTAssertEqual(coordinator.state, .postponedByUser(version: "0.1.32"))
        XCTAssertEqual(coordinator.postponedReminderVersion, "0.1.32")
        XCTAssertEqual(installed, 0)

        // User returns and clicks the gentle reminder: now show confirmation and proceed on accept.
        appIsActive = true
        XCTAssertTrue(coordinator.resumePendingRelaunchIfAny())
        XCTAssertEqual(confirmCalls.count, 1)
        XCTAssertEqual(confirmCalls[0].0, 2)
        confirmCalls[0].1(true)
        XCTAssertEqual(prepared, 1)
        XCTAssertEqual(installed, 1)
        XCTAssertEqual(coordinator.state, .idle)
    }

    @MainActor
    func testCoordinatorCancelSessionClearsWaitingConfirmingAndPostponedStates() {
        // 1. From waitingForIdle
        var snapshot = AppUpdateActivitySnapshot(claudeCacheWorking: true, runningAccountCount: 0)
        var installed = 0
        let changeSubject = PassthroughSubject<Void, Never>()
        let waitingCoordinator = AppUpdateRelaunchCoordinator(
            activitySnapshot: { snapshot },
            prepareForTermination: {},
            confirmShutdown: { _, _ in XCTFail("should not confirm after cancelSession") },
            showNotice: { _ in },
            observeActivityChanges: { handler in changeSubject.sink { handler() } }
        )
        XCTAssertTrue(waitingCoordinator.shouldPostponeRelaunch(version: "0.1.32") { installed += 1 })
        waitingCoordinator.cancelSession()
        XCTAssertEqual(waitingCoordinator.state, .idle)
        XCTAssertFalse(waitingCoordinator.hasPendingRelaunch)
        XCTAssertNil(waitingCoordinator.deferredStatusMessage)
        XCTAssertFalse(waitingCoordinator.resumePendingRelaunchIfAny())
        snapshot.claudeCacheWorking = false
        changeSubject.send()
        XCTAssertEqual(installed, 0)

        // 2. From confirmingShutdown (stale callback after cancelSession is ignored)
        var confirmCallback: ((Bool) -> Void)?
        let confirmingCoordinator = AppUpdateRelaunchCoordinator(
            activitySnapshot: { AppUpdateActivitySnapshot(runningAccountCount: 1) },
            prepareForTermination: { XCTFail("must not prepare after cancelSession") },
            confirmShutdown: { _, cb in confirmCallback = cb },
            showNotice: { _ in }
        )
        XCTAssertTrue(confirmingCoordinator.shouldPostponeRelaunch(version: "0.1.32") { installed += 1 })
        confirmingCoordinator.cancelSession()
        XCTAssertEqual(confirmingCoordinator.state, .idle)
        confirmCallback?(true)
        XCTAssertEqual(installed, 0)
        XCTAssertEqual(confirmingCoordinator.state, .idle)

        // 3. From postponedByUser
        var postponedCallback: ((Bool) -> Void)?
        let postponedCoordinator = AppUpdateRelaunchCoordinator(
            activitySnapshot: { AppUpdateActivitySnapshot(runningAccountCount: 1) },
            prepareForTermination: {},
            confirmShutdown: { _, cb in postponedCallback = cb },
            showNotice: { _ in }
        )
        XCTAssertTrue(postponedCoordinator.shouldPostponeRelaunch(version: "0.1.32") { installed += 1 })
        postponedCallback?(false)
        XCTAssertEqual(postponedCoordinator.postponedReminderVersion, "0.1.32")
        postponedCoordinator.cancelSession()
        XCTAssertEqual(postponedCoordinator.state, .idle)
        XCTAssertNil(postponedCoordinator.postponedReminderVersion)
        XCTAssertFalse(postponedCoordinator.hasPendingRelaunch)
        XCTAssertFalse(postponedCoordinator.resumePendingRelaunchIfAny())
    }

    // MARK: - Non-blocking shutdown alert presentation (B1)

    @MainActor
    func testShutdownConfirmationUsesSheetModalWhenWindowVisibleWithoutSheet() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 220),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(window.attachedSheet)

        for (response, expected) in [(NSApplication.ModalResponse.alertFirstButtonReturn, true),
                                     (NSApplication.ModalResponse.alertSecondButtonReturn, false)] {
            var scheduledBlock: (@MainActor () -> Void)?
            var activated = 0
            var sheetCalls = 0
            var modalCalls = 0
            var result: Bool?

            AppDelegate.presentShutdownConfirmation(
                runningCount: 2,
                windowProvider: { window },
                activate: { activated += 1 },
                scheduleOnRunLoop: { scheduledBlock = $0 },
                beginSheet: { alert, host, done in
                    sheetCalls += 1
                    XCTAssertTrue(host === window)
                    XCTAssertEqual(alert.informativeText, "将安全关闭 2 个环境后更新，请先保存工作。")
                    done(response)
                },
                runModal: { _ in
                    modalCalls += 1
                    return .alertSecondButtonReturn
                },
                completion: { result = $0 }
            )

            XCTAssertNotNil(scheduledBlock, "must schedule asynchronously on RunLoop")
            XCTAssertEqual(sheetCalls, 0)
            scheduledBlock?()
            XCTAssertEqual(activated, 1)
            XCTAssertEqual(sheetCalls, 1)
            XCTAssertEqual(modalCalls, 0, "must not call runModal when main window can host a non-blocking sheet")
            XCTAssertEqual(result, expected)
        }
    }

    @MainActor
    func testShutdownConfirmationFallsBackToRunLoopModalWhenWindowMissingHiddenOrHasSheet() {
        _ = NSApplication.shared
        let hidden = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 220),
                              styleMask: [.titled], backing: .buffered, defer: false)
        hidden.isReleasedWhenClosed = false
        defer { hidden.close() }

        let withSheet = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 220),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        let attached = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
                                styleMask: [.titled], backing: .buffered, defer: false)
        withSheet.isReleasedWhenClosed = false
        attached.isReleasedWhenClosed = false
        withSheet.orderBack(nil)
        withSheet.beginSheet(attached)
        defer {
            AppDelegate.dismissAttachedSheets(on: withSheet)
            attached.close()
            withSheet.close()
        }

        let cases: [(String, NSWindow?)] = [
            ("nil-window", nil),
            ("hidden-window", hidden),
            ("window-with-attached-sheet", withSheet),
        ]
        for (label, candidate) in cases {
            var scheduledBlock: (@MainActor () -> Void)?
            var sheetCalls = 0
            var modalCalls = 0
            var result: Bool?

            AppDelegate.presentShutdownConfirmation(
                runningCount: 1,
                windowProvider: { candidate },
                activate: {},
                scheduleOnRunLoop: { scheduledBlock = $0 },
                beginSheet: { _, _, _ in sheetCalls += 1 },
                runModal: { _ in modalCalls += 1; return .alertFirstButtonReturn },
                completion: { result = $0 }
            )

            scheduledBlock?()
            XCTAssertEqual(sheetCalls, 0, label)
            XCTAssertEqual(modalCalls, 1, label)
            XCTAssertEqual(result, true, label)
        }
    }

    @MainActor
    func testRunLoopScheduledModalDoesNotStarveDispatchMainQueue() {
        let completed = expectation(description: "runLoop modal finished without starving DispatchQueue.main")
        var mainQueueDrainedInsideModal = false
        var result: Bool?

        AppDelegate.presentShutdownConfirmation(
            runningCount: 1,
            windowProvider: { nil },
            activate: {},
            runModal: { _ in
                // Simulate a nested modal RunLoop while a GCD main-queue block is queued.
                // If presentShutdownConfirmation had been inside DispatchQueue.main.async,
                // this DispatchQueue.main.async canary would never drain before runModal returns.
                DispatchQueue.main.async {
                    mainQueueDrainedInsideModal = true
                }
                let deadline = Date().addingTimeInterval(0.25)
                while !mainQueueDrainedInsideModal, Date() < deadline {
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                }
                return .alertSecondButtonReturn
            },
            completion: { confirmed in
                result = confirmed
                completed.fulfill()
            }
        )

        wait(for: [completed], timeout: 2.0)
        XCTAssertTrue(mainQueueDrainedInsideModal, "DispatchQueue.main must continue draining during modal presentation")
        XCTAssertEqual(result, false)
    }

    // MARK: - Preferences presentation & subtitles

    func testPreferencesUpdateSubtitlesAndControlEnablement() {
        let autoOn = AppUpdatePresentation(
            availability: .available,
            canCheckForUpdates: true,
            automaticallyChecksForUpdates: true,
            automaticallyDownloadsUpdates: false
        )
        XCTAssertEqual(PreferencesSheet.updateSubtitle(autoOn, current: "0.1.30"), "当前版本 0.1.30 · 每天自动检查")
        XCTAssertTrue(autoOn.controlsEnabled)
        XCTAssertTrue(autoOn.autoDownloadEnabled)
        XCTAssertFalse(autoOn.hasPendingReminder)

        let autoOff = AppUpdatePresentation(
            availability: .available,
            canCheckForUpdates: true,
            automaticallyChecksForUpdates: false,
            automaticallyDownloadsUpdates: true
        )
        XCTAssertEqual(PreferencesSheet.updateSubtitle(autoOff, current: "0.1.30"), "当前版本 0.1.30 · 手动检查")
        XCTAssertTrue(autoOff.controlsEnabled)
        XCTAssertFalse(autoOff.autoDownloadEnabled, "auto-download toggle must disable when auto-check is off")

        let reminder = AppUpdatePresentation(
            availability: .available,
            canCheckForUpdates: true,
            automaticallyChecksForUpdates: true,
            automaticallyDownloadsUpdates: false,
            pendingReminderVersion: "0.1.32"
        )
        XCTAssertEqual(PreferencesSheet.updateSubtitle(reminder, current: "0.1.30"), "有新版本 0.1.32")
        XCTAssertTrue(reminder.hasPendingReminder)

        let deferred = AppUpdatePresentation(
            availability: .available,
            canCheckForUpdates: true,
            automaticallyChecksForUpdates: true,
            automaticallyDownloadsUpdates: false,
            deferredStatusMessage: "正在导出备份，完成后自动更新"
        )
        XCTAssertEqual(PreferencesSheet.updateSubtitle(deferred, current: "0.1.30"), "正在导出备份，完成后自动更新")

        let devUnavailable = AppUpdatePresentation(
            availability: .unavailable(.devBuild),
            canCheckForUpdates: false,
            automaticallyChecksForUpdates: false,
            automaticallyDownloadsUpdates: false
        )
        XCTAssertEqual(PreferencesSheet.updateSubtitle(devUnavailable, current: "0.1.30-dev"),
                       "当前版本 0.1.30-dev · 开发版不检查更新")
        XCTAssertFalse(devUnavailable.controlsEnabled)
        XCTAssertFalse(devUnavailable.autoDownloadEnabled)
        XCTAssertFalse(devUnavailable.hasPendingReminder)
    }

    // MARK: - Info.plist configuration & privacy boundary assertions

    func testInfoPlistSparkleKeysAndNoSystemProfiling() throws {
        let plistURL = appRoot.appendingPathComponent("Resources/Info.plist")
        let data = try Data(contentsOf: plistURL)
        let raw = try PropertyListSerialization.propertyList(from: data, format: nil)
        let plist = try XCTUnwrap(raw as? [String: Any])

        XCTAssertEqual(plist["SUFeedURL"] as? String, "https://cchouse.app/appcast.xml")
        XCTAssertEqual(plist["SUPublicEDKey"] as? String, "y8cYUswPAoO4zPF9Jb3cgAHGk/bx2lvBHdctHd0pq/Q=")
        XCTAssertEqual(plist["SUEnableAutomaticChecks"] as? Bool, true)
        XCTAssertEqual(plist["SUScheduledCheckInterval"] as? Int, 86400)
        XCTAssertEqual(plist["SUAutomaticallyUpdate"] as? Bool, false)
        XCTAssertEqual(plist["SUAllowsAutomaticUpdates"] as? Bool, true)
        XCTAssertEqual(plist["SUVerifyUpdateBeforeExtraction"] as? Bool, true)
        XCTAssertEqual(plist["SURequireSignedFeed"] as? Bool, true)

        // System profiling telemetry must NEVER be enabled (R1.1 / N11).
        if let profiling = plist["SUEnableSystemProfiling"] as? Bool {
            XCTAssertFalse(profiling, "SUEnableSystemProfiling must not be true")
        } else {
            XCTAssertNil(plist["SUEnableSystemProfiling"], "SUEnableSystemProfiling must be absent or false")
        }
        XCTAssertNil(plist["SUEnableSystemProfile"], "typo key SUEnableSystemProfile must not exist")
    }

    // MARK: - Module boundary lint: Sparkle only imported in app/Sources/cchouse/

    func testSparkleImportIsStrictlyScopedToExecutableTarget() throws {
        let fm = FileManager.default
        let forbiddenDirs = [
            appRoot.appendingPathComponent("Sources/CCHCore"),
            appRoot.appendingPathComponent("Sources/CCHouseKit"),
            appRoot.appendingPathComponent("Tests"),
        ]
        for dir in forbiddenDirs {
            let enumerator = try XCTUnwrap(fm.enumerator(at: dir, includingPropertiesForKeys: nil))
            for case let file as URL in enumerator where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                let lines = text.components(separatedBy: .newlines)
                for line in lines {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    XCTAssertFalse(trimmed == "import Sparkle" || trimmed.hasPrefix("import Sparkle "),
                                   "Forbidden `import Sparkle` in \(file.path)")
                }
            }
        }
        let executableUpdater = appRoot.appendingPathComponent("Sources/cchouse/SparkleUpdater.swift")
        let adapterSource = try String(contentsOf: executableUpdater, encoding: .utf8)
        XCTAssertTrue(adapterSource.contains("import Sparkle"))
        // Both objects must be created only after the availability gate passes.
        let startBody = try XCTUnwrap(adapterSource.components(separatedBy: "func startIfEligible").dropFirst().first?
            .components(separatedBy: "func checkForUpdates").first)
        let gateRange = try XCTUnwrap(startBody.range(of: "guard availability == .available"))
        for constructor in ["AppcastUserDriver(", "SPUUpdater("] {
            XCTAssertEqual(adapterSource.components(separatedBy: constructor).count, 2)
            let creation = try XCTUnwrap(startBody.range(of: constructor))
            XCTAssertLessThan(gateRange.lowerBound, creation.lowerBound)
        }

        // B1 regression guard: confirmShutdownForUpdate must never invoke runModal inside DispatchQueue.main.async.
        let delegateSource = try String(contentsOf: appRoot.appendingPathComponent("Sources/CCHouseKit/AppDelegate.swift"),
                                        encoding: .utf8)
        let confirmSection = try XCTUnwrap(delegateSource.components(separatedBy: "static func presentShutdownConfirmation")
            .dropFirst().first?
            .components(separatedBy: "private struct DevRootRefusal").first)
        XCTAssertFalse(confirmSection.contains("DispatchQueue.main.async"),
                       "shutdown confirmation must use RunLoop.main.perform / beginSheetModal, never DispatchQueue.main.async")

        // Issue #397: SparkleUpdater must log download/abort failures without showing a second NSAlert,
        // and clear stale failure state when background or manual update checks begin.
        XCTAssertTrue(adapterSource.contains("failedToDownloadUpdate"))
        XCTAssertTrue(adapterSource.contains("didAbortWithError"))
        XCTAssertTrue(adapterSource.contains("mayPerform"))
        XCTAssertTrue(adapterSource.contains(#"Logger(subsystem: "com.cchouse.app", category: "Updater")"#))
        XCTAssertFalse(adapterSource.contains("NSAlert"),
                       "SparkleUpdater must not pop a second NSAlert on download failure")
    }

    @MainActor
    func testAppcastNetworkAlertRendersInBothAppearances() throws {
        _ = NSApplication.shared
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            try verifyNetworkAlert(name, downloading: false)
            try verifyNetworkAlert(name, downloading: true)
        }
    }

    @MainActor
    private func verifyNetworkAlert(_ name: NSAppearance.Name, downloading: Bool) throws {
        let alert = AppUpdateNetworkAlert.make(reason: "无法连接更新服务器", downloading: downloading)
        alert.window.appearance = NSAppearance(named: name)
        alert.layout()
        XCTAssertEqual(alert.messageText, downloading ? "无法下载更新" : "无法检查更新")
        XCTAssertEqual(alert.informativeText, "无法连接更新服务器。请检查网络后重试。")
        XCTAssertEqual(alert.buttons.map(\.title), ["重试", "取消"])
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "\u{1b}")
        XCTAssertLessThan(alert.window.frame.width, 940)
        XCTAssertLessThan(alert.window.frame.height, 600)
        let view = try XCTUnwrap(alert.window.contentView)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        XCTAssertGreaterThan(try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).count, 1024)
    }

    func testPackageRetryRequiresConsentAndResetsOnChangeOrCancellation() {
        var retry = PackageDownloadRetry<String>()
        let lost = appcastError(NSURLErrorNetworkConnectionLost)
        XCTAssertFalse(retry.handles(lost), "No user approval for background downloads")
        XCTAssertEqual(retry.finish(lost), .none)
        retry.approve("original")
        XCTAssertTrue(retry.handles(lost))
        XCTAssertEqual(retry.finish(lost), .retry("original"))
        retry.recheck("original")
        XCTAssertFalse(retry.resume("changed"))
        XCTAssertFalse(retry.handles(lost))
        retry.approve("changed")
        XCTAssertEqual(retry.finish(lost), .retry("changed"))
        retry.recheck("changed")
        XCTAssertFalse(retry.resume(nil), "Unverified or already downloaded")
        retry.approve("original")
        XCTAssertEqual(retry.finish(nil), .none)
        XCTAssertFalse(retry.handles(lost))
        retry.recheck("original")
        XCTAssertEqual(retry.finish(appcastError(NSURLErrorCancelled)), .none)
        XCTAssertFalse(retry.resume("original"))
    }

    func testPackageRetryDoesNotCarryConsentPastAnOfferOrCanceledCheck() {
        var retry = PackageDownloadRetry<String>()
        retry.approve("a")
        XCTAssertEqual(retry.finish(appcastError(NSURLErrorNetworkConnectionLost)), .retry("a"))
        retry.recheck("a")
        XCTAssertEqual(retry.finish(appcastError(NSURLErrorCannotConnectToHost)), .offerRetry("a"))
        XCTAssertFalse(retry.resume("a"), "A fresh check without an explicit retry must ask again")
        retry.recheck("a")
        XCTAssertEqual(retry.finish(nil), .none)
        XCTAssertFalse(retry.resume("a"))
    }

    func testPackageRetryStopsAfterOneAndChecksTheEntireErrorChain() {
        var retry = PackageDownloadRetry<String>()
        let lost = appcastError(NSURLErrorNetworkConnectionLost)
        for error in [lost, appcastError(NSURLErrorTimedOut), appcastError(NSURLErrorSecureConnectionFailed, stream: -9816)] {
            retry.approve("a")
            XCTAssertEqual(retry.finish(error), .retry("a"))
            retry.recheck("a")
            XCTAssertTrue(retry.resume("a"))
            XCTAssertEqual(retry.finish(error), .offerRetry("a"))
            XCTAssertFalse(retry.handles(error))
            retry.recheck("a")
            XCTAssertEqual(retry.finish(error), .offerRetry("a"), "No nested automatic feed retry")
        }
        retry.approve("a")
        XCTAssertEqual(retry.finish(appcastError(NSURLErrorNotConnectedToInternet)), .offerRetry("a"))
        for error in [appcastError(NSURLErrorServerCertificateUntrusted), appcastError(NSURLErrorCancelled),
                      appcastError(NSURLErrorBadServerResponse), appcastError(NSURLErrorSecureConnectionFailed),
                      NSError(domain: "SUSparkleErrorDomain", code: 3001, userInfo: [NSUnderlyingErrorKey: lost])] {
            retry.approve("a")
            XCTAssertFalse(retry.handles(error))
            XCTAssertEqual(retry.finish(error), .none)
        }
    }

    private func appcastError(_ code: Int, stream: Int? = nil) -> NSError {
        var info: [String: Any] = [:]
        if let stream {
            info = ["_kCFStreamErrorDomainKey": 3, "_kCFStreamErrorCodeKey": stream]
        }
        let cause = NSError(domain: NSURLErrorDomain, code: code, userInfo: info)
        return NSError(domain: "SUSparkleErrorDomain", code: 2001, userInfo: [NSUnderlyingErrorKey: cause])
    }

    func testAppcastRetryOnlyHandlesTransientNetworkErrorsDuringFeedFetch() {
        var retry = AppcastRetry()
        let timeout = appcastError(NSURLErrorTimedOut)
        XCTAssertFalse(retry.handles(timeout))
        retry.begin(.manual)
        XCTAssertTrue(retry.handles(timeout))
        XCTAssertTrue(retry.handles(appcastError(NSURLErrorNetworkConnectionLost)))
        // Sparkle 2.10.1 wraps a real interrupted appcast response in three SUDownloadErrors.
        var nested = NSError(domain: "kCFErrorDomainCFNetwork", code: NSURLErrorNetworkConnectionLost)
        nested = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost,
                         userInfo: [NSUnderlyingErrorKey: nested])
        for _ in 0..<3 {
            nested = NSError(domain: "SUSparkleErrorDomain", code: 2001, userInfo: [NSUnderlyingErrorKey: nested])
        }
        XCTAssertTrue(retry.handles(nested))
        for code in [-9816, -9806, -9805] {
            XCTAssertTrue(retry.handles(appcastError(NSURLErrorSecureConnectionFailed, stream: code)))
        }
        let mixed = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: [
            NSMultipleUnderlyingErrorsKey: [URLError(.serverCertificateUntrusted) as NSError]
        ])
        for other in [appcastError(NSURLErrorCancelled), appcastError(NSURLErrorSecureConnectionFailed),
                      appcastError(NSURLErrorSecureConnectionFailed, stream: -9813),
                      appcastError(NSURLErrorServerCertificateUntrusted, stream: -9816),
                      NSError(domain: "SUSparkleErrorDomain", code: 2001, userInfo: [NSUnderlyingErrorKey: mixed]),
                      NSError(domain: "SUSparkleErrorDomain", code: 1000, userInfo: [NSUnderlyingErrorKey: timeout]),
                      NSError(domain: "SUSparkleErrorDomain", code: 3001, userInfo: [NSUnderlyingErrorKey: timeout]),
                      URLError(.timedOut) as NSError] {
            XCTAssertFalse(retry.handles(other), "\(other)")
        }
        retry.endFeed()
        XCTAssertFalse(retry.handles(timeout), "The same error while downloading a package must go to Sparkle")
        retry.begin(.informational)
        XCTAssertFalse(retry.handles(timeout))
    }

    func testAppcastNetworkChangeOffersManualRetryWithoutAnotherAutomaticRequest() {
        for code in [NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost,
                     NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed] {
            let unreachable = appcastError(code)
            var retry = AppcastRetry()
            retry.begin(.manual)
            XCTAssertEqual(retry.finish(appcastError(NSURLErrorNetworkConnectionLost), automaticChecks: true),
                           .retry(.manual))
            retry.begin(.manual)
            XCTAssertTrue(retry.handles(unreachable))
            XCTAssertEqual(retry.finish(unreachable, automaticChecks: true), .offerRetry)
            retry.begin(.manual)
            XCTAssertEqual(retry.finish(unreachable, automaticChecks: true), .offerRetry)
            retry.begin(.background)
            XCTAssertEqual(retry.finish(unreachable, automaticChecks: true), .none)
        }
    }

    func testAppcastRetryPreservesKindAndBudgetAndResetsAfterCompletion() {
        let timeout = appcastError(NSURLErrorTimedOut)
        for kind in [AppUpdateCheckKind.manual, .background] {
            var retry = AppcastRetry()
            retry.begin(kind)
            XCTAssertEqual(retry.finish(timeout, automaticChecks: true), .retry(kind))
            retry.begin(kind)
            XCTAssertEqual(retry.finish(timeout, automaticChecks: true), kind == .manual ? .offerRetry : .none)
            retry.begin(kind)
            XCTAssertEqual(retry.finish(timeout, automaticChecks: true), .retry(kind))
            retry.begin(kind)
            XCTAssertEqual(retry.finish(nil, automaticChecks: true), .none)
            retry.begin(kind)
            XCTAssertEqual(retry.finish(timeout, automaticChecks: true), .retry(kind))
        }
        var retry = AppcastRetry()
        retry.begin(.background)
        XCTAssertEqual(retry.finish(timeout, automaticChecks: false), .none)
        retry.begin(.manual)
        XCTAssertEqual(retry.finish(timeout, automaticChecks: false), .retry(.manual))
        retry.begin(.manual)
        XCTAssertEqual(retry.finish(appcastError(NSURLErrorCancelled), automaticChecks: false), .none)
    }

    // MARK: - Download failure classification, tracking & inline fallback (#397)

    func testDownloadFailureClassificationExtractsCFStream9816AndURLErrors() {
        let cfStreamError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorSecureConnectionFailed,
            userInfo: [
                "_kCFStreamErrorDomainKey": 3,
                "_kCFStreamErrorCodeKey": -9816,
            ]
        )
        let sparkleWrapped = NSError(
            domain: "SUSparkleErrorDomain",
            code: 2001,
            userInfo: [NSUnderlyingErrorKey: cfStreamError]
        )
        let summary9816 = AppUpdateDownloadFailure.classify(sparkleWrapped)
        XCTAssertEqual(summary9816.userReason, "网络连接中断")
        XCTAssertFalse(summary9816.isCancellationOrNoUpdate)
        XCTAssertTrue(summary9816.logSummary.contains("SUSparkleErrorDomain"))
        XCTAssertTrue(summary9816.logSummary.contains("2001"))
        XCTAssertTrue(summary9816.logSummary.contains("NSURLErrorDomain"))
        XCTAssertTrue(summary9816.logSummary.contains("-1200"))
        XCTAssertTrue(summary9816.logSummary.contains("-9816"))

        let timedOut = AppUpdateDownloadFailure.classify(URLError(.timedOut))
        XCTAssertEqual(timedOut.userReason, "连接超时")
        XCTAssertFalse(timedOut.isCancellationOrNoUpdate)

        let lost = AppUpdateDownloadFailure.classify(URLError(.networkConnectionLost))
        XCTAssertEqual(lost.userReason, "网络连接中断")

        let cannotConnect = AppUpdateDownloadFailure.classify(URLError(.cannotConnectToHost))
        XCTAssertEqual(cannotConnect.userReason, "无法连接更新服务器")

        let dnsFailed = AppUpdateDownloadFailure.classify(URLError(.dnsLookupFailed))
        XCTAssertEqual(dnsFailed.userReason, "无法连接更新服务器")

        let offline = AppUpdateDownloadFailure.classify(URLError(.notConnectedToInternet))
        XCTAssertEqual(offline.userReason, "网络未连接")

        let genericTLS = AppUpdateDownloadFailure.classify(URLError(.secureConnectionFailed))
        XCTAssertEqual(genericTLS.userReason, "安全连接失败")

        let noUpdate = AppUpdateDownloadFailure.classify(NSError(domain: "SUSparkleErrorDomain", code: 1001))
        XCTAssertTrue(noUpdate.isNoUpdate)
        XCTAssertTrue(noUpdate.isCancellationOrNoUpdate)

        let canceledInstall = AppUpdateDownloadFailure.classify(NSError(domain: "SUSparkleErrorDomain", code: 4007))
        XCTAssertTrue(canceledInstall.isCancellation)
        XCTAssertTrue(canceledInstall.isCancellationOrNoUpdate)

        let canceledURL = AppUpdateDownloadFailure.classify(URLError(.cancelled))
        XCTAssertTrue(canceledURL.isCancellation)
        XCTAssertTrue(canceledURL.isCancellationOrNoUpdate)
    }

    func testDownloadFailureInlineMessageFormatting() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(
            AppUpdateDownloadFailure(version: "0.1.33", reason: "网络连接中断", occurredAt: now).inlineMessage,
            "上次下载 v0.1.33 失败（网络连接中断）"
        )
        XCTAssertEqual(
            AppUpdateDownloadFailure(version: "v0.1.33", reason: "连接超时", occurredAt: now).inlineMessage,
            "上次下载 v0.1.33 失败（连接超时）"
        )
        XCTAssertEqual(
            AppUpdateDownloadFailure(version: nil, reason: "无法连接更新服务器", occurredAt: now).inlineMessage,
            "上次更新失败（无法连接更新服务器）"
        )
    }

    func testFailureTrackerRecordsPreservesVersionAcrossAbortAndClearsOnRetryOrSuccess() {
        var tracker = AppUpdateFailureTracker()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let cf9816 = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorSecureConnectionFailed,
            userInfo: ["_kCFStreamErrorDomainKey": 3, "_kCFStreamErrorCodeKey": -9816]
        )

        // 1. Download failure records version + reason.
        let downloadResult = tracker.recordDownloadFailure(version: "0.1.33", error: cf9816, at: t0)
        XCTAssertTrue(downloadResult.changed)
        XCTAssertEqual(tracker.lastFailure, AppUpdateDownloadFailure(version: "0.1.33", reason: "网络连接中断", occurredAt: t0))

        // 2. Subsequent Sparkle didAbortWithError in the same session keeps version "0.1.33".
        let wrappedAbort = NSError(domain: "SUSparkleErrorDomain", code: 2001, userInfo: [NSUnderlyingErrorKey: cf9816])
        let abortAfterDownload = tracker.recordAbort(error: wrappedAbort, at: t0.addingTimeInterval(1))
        XCTAssertFalse(abortAfterDownload.changed)
        XCTAssertEqual(tracker.lastFailure?.version, "0.1.33")
        XCTAssertEqual(tracker.lastFailure?.reason, "网络连接中断")

        // 3. Starting a new check clears the previous failure.
        XCTAssertTrue(tracker.beginCheckOrClear())
        XCTAssertNil(tracker.lastFailure)
        XCTAssertFalse(tracker.beginCheckOrClear())

        // 4. Appcast/check abort without download failure records failure with nil version.
        let checkAbort = tracker.recordAbort(error: URLError(.timedOut), at: t0.addingTimeInterval(2))
        XCTAssertTrue(checkAbort.changed)
        XCTAssertEqual(tracker.lastFailure, AppUpdateDownloadFailure(version: nil, reason: "连接超时", occurredAt: t0.addingTimeInterval(2)))

        // 5. SUNoUpdateError clears previous failure.
        let noUpdateAbort = tracker.recordAbort(error: NSError(domain: "SUSparkleErrorDomain", code: 1001), at: t0.addingTimeInterval(3))
        XCTAssertTrue(noUpdateAbort.changed)
        XCTAssertNil(tracker.lastFailure)

        // 6. User cancellation does not record a failure.
        let cancelResult = tracker.recordAbort(error: URLError(.cancelled), at: t0.addingTimeInterval(4))
        XCTAssertFalse(cancelResult.changed)
        XCTAssertNil(tracker.lastFailure)

        // 7. Scheduled background update check clears stale download failure when it begins.
        _ = tracker.recordDownloadFailure(version: "0.1.33", error: cf9816, at: t0.addingTimeInterval(5))
        XCTAssertNotNil(tracker.lastFailure)
        XCTAssertFalse(tracker.willPerformUpdateCheck(.informational))
        XCTAssertNotNil(tracker.lastFailure)
        XCTAssertTrue(tracker.willPerformUpdateCheck(.background))
        XCTAssertNil(tracker.lastFailure)
        XCTAssertFalse(tracker.willPerformUpdateCheck(.background))

        // 8. Manual update check also clears stale download failure when it begins.
        _ = tracker.recordDownloadFailure(version: "0.1.33", error: URLError(.timedOut), at: t0.addingTimeInterval(6))
        XCTAssertNotNil(tracker.lastFailure)
        XCTAssertTrue(tracker.willPerformUpdateCheck(.manual))
        XCTAssertNil(tracker.lastFailure)
    }

    @MainActor
    func testPresentationProjectsLastDownloadFailureAndOfficialDownloadPageValidation() throws {
        let failure = AppUpdateDownloadFailure(version: "0.1.33", reason: "网络连接中断",
                                               occurredAt: Date(timeIntervalSince1970: 1_700_000_000))
        let updater = StubAppUpdater(availability: .available, canCheckForUpdates: true, lastDownloadFailure: failure)
        XCTAssertEqual(updater.presentation.lastDownloadFailure, failure)

        XCTAssertTrue(MaintenanceCenter.isOfficialDownloadPage(MaintenanceCenter.websiteURL))
        XCTAssertTrue(MaintenanceCenter.isOfficialDownloadPage(URL(string: "https://cchouse.app/")!))
        XCTAssertFalse(MaintenanceCenter.isOfficialDownloadPage(URL(string: "http://cchouse.app/")!))
        XCTAssertFalse(MaintenanceCenter.isOfficialDownloadPage(URL(string: "https://evil.example/")!))
        XCTAssertFalse(MaintenanceCenter.isOfficialDownloadPage(URL(string: "https://cchouse.app:8443/")!))
        var withUser = try XCTUnwrap(URLComponents(string: "https://cchouse.app/"))
        withUser.user = "fixture"
        XCTAssertFalse(MaintenanceCenter.isOfficialDownloadPage(try XCTUnwrap(withUser.url)))

        let prefsSource = try String(contentsOf: appRoot.appendingPathComponent("Sources/CCHouseKit/UI/PreferencesSheet.swift"),
                                     encoding: .utf8)
        XCTAssertTrue(prefsSource.contains("state.lastDownloadFailure"))
        XCTAssertTrue(prefsSource.contains("前往官网下载"))
        XCTAssertTrue(prefsSource.contains("model.updater.openDownloadPage()"))
    }
}

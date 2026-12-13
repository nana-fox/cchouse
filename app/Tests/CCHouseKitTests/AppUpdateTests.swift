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

    private(set) var startCount = 0
    private(set) var checkCount = 0
    private(set) var openReminderCount = 0
    private(set) var openReleasePageCount = 0
    private let subject = PassthroughSubject<Void, Never>()
    var stateDidChange: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }

    init(availability: AppUpdateAvailability = .available,
         canCheckForUpdates: Bool = true,
         automaticallyChecksForUpdates: Bool = true,
         automaticallyDownloadsUpdates: Bool = false,
         pendingReminderVersion: String? = nil,
         deferredStatusMessage: String? = nil) {
        self.availability = availability
        self.canCheckForUpdates = canCheckForUpdates
        self.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        self.automaticallyDownloadsUpdates = automaticallyDownloadsUpdates
        self.pendingReminderVersion = pendingReminderVersion
        self.deferredStatusMessage = deferredStatusMessage
    }

    func startIfEligible(host: AppUpdaterHost) { startCount += 1 }
    func checkForUpdates() { checkCount += 1 }
    func openPendingReminder() { openReminderCount += 1 }
    func openReleasePage() { openReleasePageCount += 1 }
}

final class AppUpdateTests: XCTestCase {
    private var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - 5-fold non-production / isolation startup suppression gate (N1)

    func testProductionEnvironmentAllowsUpdaterStartup() {
        let defaultRoot = URL(fileURLWithPath: "/Users/example/Library/Application Support/cchouse", isDirectory: true)
        let env = AppUpdateEnvironment(
            devBuild: false,
            environment: [:],
            defaultDataRoot: defaultRoot,
            bundlePath: "/Applications/cchouse.app",
            isReadOnlyVolume: false
        )
        XCTAssertEqual(env.suppressions(), [])
        XCTAssertEqual(env.availability(), .available)
        XCTAssertTrue(env.availability().isAvailable)
    }

    func testFiveSuppressionGatesIndividuallyBlockStartup() {
        let defaultRoot = URL(fileURLWithPath: "/Users/example/Library/Application Support/cchouse", isDirectory: true)

        // 1. Dev build (com.cchouse.app.dev)
        let dev = AppUpdateEnvironment(
            devBuild: true,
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
                       "将安全关闭 3 个账号环境后更新，请先保存工作。")
    }

    func testRelaunchGateDefersEveryActiveTaskEvenWhenAccountsAreRunning() {
        let cases: [(String, AppUpdateActivitySnapshot, String)] = [
            ("accountOperation", .init(accountOperation: "导出备份", runningAccountCount: 2), "导出备份"),
            ("accountUpgrading", .init(accountUpgrading: true, runningAccountCount: 1), "升级账号环境"),
            ("baseSetupWorking", .init(baseSetupWorking: true, runningAccountCount: 0), "准备运行环境"),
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
        XCTAssertTrue(adapterSource.contains("startingUpdater: false"))
    }
}

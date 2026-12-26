import AppKit
import CCHCore
import Combine
import CryptoKit
import XCTest
@testable import CCHouseKit

@MainActor
private final class AvailableStubUpdater: AppUpdating {
    var availability: AppUpdateAvailability = .available
    var canCheckForUpdates = true
    var automaticallyChecksForUpdates = true
    var automaticallyDownloadsUpdates = false
    var pendingReminderVersion: String?
    var deferredStatusMessage: String?
    private(set) var checkRequests = 0
    private let subject = PassthroughSubject<Void, Never>()
    var stateDidChange: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }

    func startIfEligible(host: AppUpdaterHost) {}
    func checkForUpdates() { checkRequests += 1 }
    func openPendingReminder() { checkRequests += 1 }
}

@MainActor
final class GlobalSheetOAuthTests: XCTestCase {
    func testQuitMenusRouteThroughDelegateAndRespectBackup() throws {
        _ = NSApplication.shared
        try withModel(ready: true) { model in
            let account = try addAccount("cc01", to: model)
            let delegate = AppDelegate(model: model) { _ in }
            let main = delegate.buildMainMenu()
            let status = NSMenu()
            delegate.menuNeedsUpdate(status)
            let app = try XCTUnwrap(main.items.first?.submenu)
            let quit = try XCTUnwrap(app.item(withTitle: "退出 cchouse"))
            let statusQuit = try XCTUnwrap(status.item(withTitle: "退出 cchouse"))
            XCTAssertEqual(quit.keyEquivalent, "q")
            XCTAssertEqual(quit.keyEquivalentModifierMask, .command)
            XCTAssertEqual(quit.action, statusQuit.action)
            for item in [quit, statusQuit] {
                XCTAssertTrue(item.target === delegate)
                XCTAssertNotEqual(item.action, #selector(NSApplication.terminate(_:)))
                model.sheet = .exportBackup(account)
                let permit = try XCTUnwrap(account.beginOperation(.exportBackup))
                XCTAssertTrue(delegate.validateMenuItem(item), "⌘Q must be able to explain why quit is blocked")
                delegate.requestMenuQuit { XCTFail("Quit interrupted an export") }
                XCTAssertEqual(model.toast?.message, "正在导出备份，请稍后退出")
                XCTAssertEqual(account.operation, permit)
                XCTAssertFalse(model.isQuitting)
                XCTAssertNotNil(model.sheet)
                account.finishOperation(permit)
                let token = model.beginBackupTransfer(.uploading)
                delegate.requestMenuQuit { XCTFail("Quit interrupted an upload") }
                XCTAssertEqual(model.toast?.message, "正在上传备份链接，请稍后退出")
                model.endBackupTransfer(token)
                model.sheetDismissDisabled = true
                delegate.requestMenuQuit { XCTFail("Quit dismissed a locked sheet") }
                XCTAssertNotNil(model.sheet)
                model.sheet = nil
                XCTAssertTrue(delegate.validateMenuItem(item))
            }
        }
    }

    func testMenuQuitAllowsRecoveryAfterStopTimeoutButStillProtectsOtherAccounts() throws {
        _ = NSApplication.shared
        try withModel(ready: true) { model in
            let stuck = try addAccount("cc01", to: model)
            let other = try addAccount("cc02", to: model)
            let delegate = AppDelegate(model: model) { _ in }
            let reset = try XCTUnwrap(stuck.beginOperation(.reset))
            stuck.setVMStateForTesting(.stopping)
            stuck.stopWedged = true
            stuck.finishOperation(reset)
            XCTAssertEqual(stuck.operation, reset)
            XCTAssertNotNil(model.updateActivitySnapshot().accountOperation, "Update must still wait")
            let export = try XCTUnwrap(other.beginOperation(.exportBackup))
            delegate.requestMenuQuit { XCTFail("Another account is still exporting") }
            other.finishOperation(export)
            let menu = delegate.buildMainMenu()
            let item = try XCTUnwrap(menu.items.first?.submenu?.item(withTitle: "退出 cchouse"))
            XCTAssertTrue(delegate.validateMenuItem(item))
            var requested = false
            delegate.requestMenuQuit { requested = true }
            XCTAssertTrue(requested, "The recovery instructions require restarting cchouse")
            XCTAssertEqual(stuck.operation, reset, "Only stopAll may revoke the retained permit")
        }
    }

    func testMenuQuitAllowsCancellableDownloadButNotInstallation() throws {
        _ = NSApplication.shared
        try withModel(ready: true) { model in
            let delegate = AppDelegate(model: model) { _ in }
            model.claudeCache.setStateForTesting(.working(title: "下载", detail: nil, fraction: 0.5))
            XCTAssertTrue(model.updateActivitySnapshot().claudeCacheWorking)
            var requested = false
            delegate.requestMenuQuit { requested = true }
            XCTAssertTrue(requested)
            model.baseSetup.setStateForTesting(.working(title: "安装", detail: nil, fraction: 0.5))
            delegate.requestMenuQuit { XCTFail("Quit interrupted installation") }
            XCTAssertEqual(model.toast?.message, "正在准备系统组件，请稍后退出")
        }
    }

    func testQuitPreparationCancelsDialogAndSheetWithoutConfirming() throws {
        _ = NSApplication.shared
        try withModel(ready: true) { model in
            let account = try addAccount("cc01", to: model)
            let delegate = AppDelegate(model: model) { _ in }
            for sheet in [AppModel.Sheet.extensions, .accountEntry(.new, prefill: "draft"), .preferences] {
                model.sheet = sheet
                model.dialog = .delete(account)
                var requested = false
                delegate.requestMenuQuit {
                    XCTAssertNil(model.sheet)
                    XCTAssertNil(model.dialog)
                    requested = true
                }
                XCTAssertTrue(requested)
                XCTAssertTrue(model.runtime(account.id) === account)
            }
        }
    }

    func testAccountShortcutsCannotReplaceExportOrDialogAndRestoreKeepsWizardDraft() throws {
        _ = NSApplication.shared
        try withModel(ready: true) { model in
            let account = try addAccount("cc01", to: model)
            let delegate = AppDelegate(model: model) { _ in }
            let menu = NSMenu()
            let create = menu.addItem(withTitle: "新建账号…", action: NSSelectorFromString("newAccount"), keyEquivalent: "n")
            let restore = menu.addItem(withTitle: "从备份恢复账号…", action: NSSelectorFromString("restoreBackup"), keyEquivalent: "r")
            restore.keyEquivalentModifierMask = [.command, .shift]
            for item in menu.items { item.target = delegate }
            menu.update()
            XCTAssertTrue(create.isEnabled && restore.isEnabled)
            let permit = try XCTUnwrap(account.beginOperation(.exportBackup))
            for item in menu.items {
                model.sheet = .exportBackup(account)
                menu.update()
                XCTAssertFalse(item.isEnabled)
                _ = delegate.perform(try XCTUnwrap(item.action))
                XCTAssertEqual(model.sheet?.id, AppModel.Sheet.exportBackup(account).id)
                XCTAssertEqual(account.operation, permit)
            }
            account.finishOperation(permit)
            model.sheet = nil
            model.dialog = .error("示例错误")
            menu.update()
            for item in menu.items {
                XCTAssertFalse(item.isEnabled)
                _ = delegate.perform(try XCTUnwrap(item.action))
                XCTAssertNil(model.sheet)
            }
            model.dialog = nil
            model.newAccount(prefill: "draft")
            menu.update()
            XCTAssertFalse(create.isEnabled)
            XCTAssertTrue(restore.isEnabled)
            let before = model.accountEntryRestoreRequest
            _ = delegate.perform(try XCTUnwrap(restore.action))
            guard case .accountEntry(.new, "draft")? = model.sheet else { return XCTFail("Draft replaced") }
            XCTAssertEqual(model.accountEntryRestoreRequest, before + 1)
            model.dialog = .error("示例错误")
            model.restoreBackup()
            XCTAssertEqual(model.accountEntryRestoreRequest, before + 1)
        }
    }

    func testGlobalMenuItemsRespectAnActiveSheet() throws {
        _ = NSApplication.shared
        let updater = AvailableStubUpdater()
        try withModel(updater: updater) { model in
            let account = try addAccount("cc01", to: model)
            let permit = try XCTUnwrap(account.beginOperation(.exportBackup))
            defer { account.finishOperation(permit) }
            var diagnosticsRequests = 0
            let delegate = AppDelegate(model: model) { _ in diagnosticsRequests += 1 }
            let commands = [
                ("设置…", "preferences"), ("检查更新…", "checkUpdates"),
                ("cchouse 使用说明", "openGuide"), ("导出诊断包…", "exportDiagnostics"),
                ("扩展管理…", "extensions"),
            ]
            let menu = NSMenu()
            for (title, selector) in commands {
                menu.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: "").target = delegate
            }
            let status = NSMenu()
            delegate.menuNeedsUpdate(status)
            let statusItems = try ["设置…", "扩展管理…"].map { try XCTUnwrap(status.item(withTitle: $0)) }

            for sheet in [AppModel.Sheet.exportBackup(account), .accountEntry(.new, prefill: nil),
                          .accountEntry(.restore, prefill: nil), .baseSetup, .guide] {
                model.sheet = sheet
                menu.update()
                status.update()
                for item in menu.items + statusItems {
                    XCTAssertFalse(item.isEnabled, "\(item.title) should be disabled over \(sheet.id)")
                    // Bypass menu validation to exercise the action guard as well.
                    model.sheet = sheet
                    let checksBefore = updater.checkRequests
                    let requests = diagnosticsRequests
                    _ = delegate.perform(try XCTUnwrap(item.action))
                    XCTAssertEqual(model.sheet?.id, sheet.id, item.title)
                    XCTAssertEqual(updater.checkRequests, checksBefore, item.title)
                    XCTAssertEqual(diagnosticsRequests, requests, item.title)
                    XCTAssertEqual(account.operation, permit)
                }
            }

            model.sheet = nil
            model.dialog = .error("示例错误")
            menu.update()
            status.update()
            for item in menu.items + statusItems { XCTAssertFalse(item.isEnabled, item.title) }

            model.dialog = nil
            menu.update()
            status.update()
            for item in menu.items + statusItems { XCTAssertTrue(item.isEnabled, item.title) }
        }
    }

    func testBrowserNoticeKeepsTheOtherAccountsCurrentTab() throws {
        try withModel { model in
            let original = try addAccount("cc01", to: model)
            original.browserOpened = true
            let other = try addAccount("cc02", to: model)
            model.tab = .browser

            model.returnToTerminal(from: original)

            XCTAssertTrue(model.selected === other)
            XCTAssertEqual(model.tab, .browser)
            XCTAssertTrue(original.browserOpened)
        }
    }

    func testBrowserNoticeDoesNotNavigateAReplacementRuntimeWithTheSameID() throws {
        try withModel { model in
            let original = try addAccount("cc01", to: model)
            original.browserOpened = true
            model.delete(original)
            XCTAssertNil(model.runtime(original.id))
            let replacement = try addAccount("cc01", to: model)
            replacement.browserOpened = true
            XCTAssertFalse(original === replacement)
            XCTAssertEqual(model.selectedID, original.id)
            model.tab = .browser

            model.returnToTerminal(from: original)

            XCTAssertTrue(model.selected === replacement)
            XCTAssertEqual(model.tab, .browser)
            model.dismissBrowserOpened(original)
            XCTAssertTrue(replacement.browserOpened)
        }
    }

    func testBrowserNoticeReturnsToTerminalForTheOriginalSelectedRuntime() throws {
        try withModel { model in
            let account = try addAccount("cc01", to: model)
            account.applyUIPreviewState(mode: .hostDirect, claude: nil)
            account.browserOpened = true
            model.tab = .browser

            model.returnToTerminal(from: account)

            XCTAssertEqual(model.tab, .terminal)
            XCTAssertFalse(account.browserOpened)
        }
    }

    private func withModel(ready: Bool = false, updater: (any AppUpdating)? = nil, _ test: (AppModel) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/tmp/cch290-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        if ready {
            try AccountStore(paths: paths).prepareDirectories()
            let media = Data("fixture".utf8)
            let hash = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
            try media.write(to: paths.baseDisk)
            try media.write(to: paths.baseEFI)
            try BaseManifest(version: "13.20261204.1", diskID: hash, diskSHA256: hash,
                             diskSize: UInt64(media.count), efiSHA256: hash).encoded().write(to: paths.baseManifest)
            let directory = paths.claudeVersionsDir.appendingPathComponent("2.1.1")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileOps.writeAtomically(media, to: directory.appendingPathComponent("claude"), mode: 0o700)
            try Data("2.1.1\n".utf8).write(to: paths.claudeCurrentFile)
        }
        let model = try AppModel(paths: paths, secrets: nil, updater: updater)
        defer { model.shutdownControl() }
        try test(model)
    }

    private func addAccount(_ rawID: String, to model: AppModel) throws -> AccountRuntime {
        let id = try XCTUnwrap(AccountID(rawID))
        try FileManager.default.createDirectory(at: model.store.paths.accountDir(id), withIntermediateDirectories: true)
        let config = try model.store.save(AccountConfig(id: id, displayName: rawID, macAddress: "02:11:22:33:44:55",
                                                       cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                                                       createdAt: Date(), machineIdB64: "AAAA"))
        return model.added(config)
    }
}

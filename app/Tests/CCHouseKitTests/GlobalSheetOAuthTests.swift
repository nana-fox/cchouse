import AppKit
import CCHCore
import XCTest
@testable import CCHouseKit

@MainActor
final class GlobalSheetOAuthTests: XCTestCase {
    func testGlobalMenuItemsRespectAnActiveSheet() throws {
        _ = NSApplication.shared
        try withModel { model in
            let account = try addAccount("cc01", to: model)
            let permit = try XCTUnwrap(account.beginOperation(.exportBackup))
            defer { account.finishOperation(permit) }
            var diagnosticsRequests = 0
            let delegate = AppDelegate(model: model) { _ in diagnosticsRequests += 1 }
            let commands = [
                ("偏好设置…", "preferences"), ("检查更新…", "checkUpdates"),
                ("cchouse 使用说明", "openGuide"), ("导出诊断包…", "exportDiagnostics"),
                ("扩展管理…", "extensions"),
            ]
            let menu = NSMenu()
            for (title, selector) in commands {
                menu.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: "").target = delegate
            }
            let status = NSMenu()
            delegate.menuNeedsUpdate(status)
            let statusItems = try ["偏好设置…", "扩展管理…"].map { try XCTUnwrap(status.item(withTitle: $0)) }

            for sheet in [AppModel.Sheet.exportBackup(account), .accountEntry(.new, prefill: nil),
                          .accountEntry(.restore, prefill: nil), .baseSetup, .guide] {
                model.sheet = sheet
                menu.update()
                status.update()
                for item in menu.items + statusItems {
                    XCTAssertFalse(item.isEnabled, "\(item.title) should be disabled over \(sheet.id)")
                    // Bypass menu validation to exercise the action guard as well.
                    model.sheet = sheet
                    let update = model.maintenance.update
                    let requests = diagnosticsRequests
                    _ = delegate.perform(try XCTUnwrap(item.action))
                    XCTAssertEqual(model.sheet?.id, sheet.id, item.title)
                    XCTAssertEqual(model.maintenance.update, update, item.title)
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

    func testOAuthCompletionKeepsTheOtherAccountsCurrentTab() throws {
        try withModel { model in
            let original = try addAccount("cc01", to: model)
            model.oauthPending = original.id
            let other = try addAccount("cc02", to: model)
            model.tab = .browser

            model.finishOAuth(original)

            XCTAssertTrue(model.selected === other)
            XCTAssertEqual(model.tab, .browser)
            XCTAssertNil(model.oauthPending)
        }
    }

    func testOAuthCompletionDoesNotNavigateAReplacementRuntimeWithTheSameID() throws {
        try withModel { model in
            let original = try addAccount("cc01", to: model)
            model.oauthPending = original.id
            model.delete(original)
            XCTAssertNil(model.runtime(original.id))
            let replacement = try addAccount("cc01", to: model)
            XCTAssertFalse(original === replacement)
            XCTAssertEqual(model.selectedID, original.id)
            model.tab = .browser

            model.finishOAuth(original)

            XCTAssertTrue(model.selected === replacement)
            XCTAssertEqual(model.tab, .browser)
            XCTAssertNil(model.oauthPending)
        }
    }

    func testOAuthCompletionReturnsToTerminalForTheOriginalSelectedRuntime() throws {
        try withModel { model in
            let account = try addAccount("cc01", to: model)
            model.oauthPending = account.id
            model.tab = .browser

            model.finishOAuth(account)

            XCTAssertEqual(model.tab, .terminal)
            XCTAssertNil(model.oauthPending)
        }
    }

    private func withModel(_ test: (AppModel) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/tmp/cch290-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try AppModel(paths: CCHPaths(root: root))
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

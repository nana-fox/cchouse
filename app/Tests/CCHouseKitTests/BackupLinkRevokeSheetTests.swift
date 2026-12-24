import AppKit
import CCHCore
import Darwin
import SwiftUI
import XCTest
@testable import CCHouseKit

/// A revoked link whose local record could not be cleared must say so and offer a retry, and stay
/// recoverable after the sheet is reopened. Drives the real export sheet through its accessibility tree
/// against the loopback server, using only API that predates the fix.
@MainActor
final class BackupLinkRevokeSheetTests: XCTestCase {
    private var root: URL!
    private var model: AppModel!
    private var server: LocalBackupLinkServer!
    private var window: NSWindow?
    private let linkID = "Sheet557Link12345678"
    private let revokeToken = "rev_557_fixture"

    private var secretURL: URL { model.store.paths.backupLinkSecret(AccountID("audit")!) }
    private var deleteCount: Int { server.observedRequests.filter { $0.method == "DELETE" }.count }

    /// `reopened`: the form of a new sheet instead of the page of the link just created.
    private func prepare(reopened: Bool = false, expiresIn: TimeInterval = 86_400, pending: Bool = false,
                         randomPassword: String? = nil) throws -> NSView {
        _ = NSApplication.shared
        // Short root under /tmp: control.sock must fit a unix socket path.
        root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch557-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        try store.save(AccountConfig(id: AccountID("audit")!, displayName: "示例账号", macAddress: "02:11:22:33:44:55",
                                     cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "MACH-557"))
        model = try AppModel(paths: paths)
        server = LocalBackupLinkServer()
        try server.start()
        server.seedActiveLink(linkID: linkID, revokeToken: revokeToken, payload: Data("fixture".utf8))

        let expiresAt = Date().addingTimeInterval(expiresIn)
        let url = "https://cchouse.app/b/\(linkID)"
        let rt = try XCTUnwrap(model.selected)
        try saveRecord(linkID, expiresAt: expiresAt, pending: pending)
        let client = BackupLinkClient()
        client.baseURLForTesting = server.baseURL
        client.allowsLoopbackHTTPForTesting = true
        if reopened { return show(ExportBackupSheet(rt: rt, linkClient: client)) }
        let receipt = BackupLinkReceipt(linkID: linkID, url: url, revokeToken: revokeToken, size: 7, expiresAt: expiresAt)
        return show(ExportBackupSheet(rt: rt, previewPhase: .linkCreated(receipt, randomPassword: randomPassword), linkClient: client))
    }

    private func saveRecord(_ linkID: String, expiresAt: Date = Date().addingTimeInterval(86_400), pending: Bool = false) throws {
        try model.store.saveBackupLinkRecord(
            BackupLinkRecord(accountMachineIDB64: "MACH-557",
                             active: .init(linkID: linkID, url: "https://cchouse.app/b/\(linkID)", revokeToken: revokeToken,
                                           createdAt: Date(), expiresAt: expiresAt),
                             activationPending: pending
                                ? .init(linkID: "Pending557Link123456", revokeToken: "rev_557_pending", replacesRevokeToken: revokeToken,
                                        uploadExpiresAt: Date().addingTimeInterval(3600))
                                : nil),
            for: AccountID("audit")!
        )
    }

    override func tearDown() {
        setAssistiveClient(false)
        dispose()
    }

    private func dispose() {
        window?.contentView = nil
        window?.close()
        window = nil
        server?.stop()
        server = nil
        if model != nil {
            _ = chflags(secretURL.path, 0)
            model.shutdownControl()
            model = nil
        }
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
    }

    func testExportWarnsOnlyWhileExternalSessionsExist() throws {
        let host = try prepare(reopened: true)
        let rt = try XCTUnwrap(model.selected)
        let warning = "导出会断开此环境的外部终端和 SSH 连接，正在运行的命令可能中断。请先保存工作。"
        func showsWarning() -> Bool { labels(.staticText, in: host).contains(warning) }
        XCTAssertFalse(showsWarning())
        rt.externalSessionOpened()
        settle(host)
        XCTAssertTrue(showsWarning())
        XCTAssertNotNil(button("取消", in: host))
        XCTAssertNotNil(button("保存到本机", in: host))
        XCTAssertNotNil(button("生成备份链接", in: host))
        rt.externalSessionClosed()
        settle(host)
        XCTAssertFalse(showsWarning())
        XCTAssertNil(rt.operation)
    }

    func testLocalSuccessOnlyOffersGeneratedPasswordWithoutRevealingIt() throws {
        _ = try prepare(reopened: true)
        let rt = try XCTUnwrap(model.selected)
        let file = root.appendingPathComponent("sample.cchbackup")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let form = show(ExportBackupSheet(rt: rt, passwordPasteboard: board))
        XCTAssertTrue(try XCTUnwrap(button("生成随机密码", in: form)).press())
        settle(form)
        XCTAssertTrue(try XCTUnwrap(button("复制密码", in: form)).press())
        let password = try XCTUnwrap(board.string(forType: .string))
        board.clearContents()
        let notice = "关闭后将无法再查看密码，请先保存。"
        let manual = show(ExportBackupSheet(rt: rt, previewPhase: .done(file), passwordPasteboard: board))
        XCTAssertNil(button("复制密码", in: manual))
        XCTAssertFalse(labels(.staticText, in: manual).contains(notice))
        let generated = show(ExportBackupSheet(rt: rt, previewPhase: .done(file, randomPassword: password),
                                               passwordPasteboard: board))
        XCTAssertTrue(labels(.staticText, in: generated).contains(notice))
        XCTAssertFalse(labels(.staticText, in: generated).contains { $0.contains(password) })
        XCTAssertNotNil(button("完成", in: generated))
        XCTAssertNotNil(button("在访达中显示", in: generated))
        XCTAssertNil(board.string(forType: .string))
        XCTAssertTrue(try XCTUnwrap(button("复制密码", in: generated)).press())
        XCTAssertTrue(board.string(forType: .string) == password)
        XCTAssertTrue(board.types?.contains(BackupPassphraseClipboard.marker) == true)
    }

    func testWriteFailureAfterRevokeOffersLocalOnlyRetry() throws {
        let host = try prepare()
        XCTAssertEqual(chflags(secretURL.path, UInt32(UF_IMMUTABLE)), 0)

        XCTAssertTrue(try XCTUnwrap(button("撤销链接", in: host)).press())
        guard wait(host, until: { self.button("重试清理", in: host) != nil }) else {
            return XCTFail("the local record survived the revocation without any notice or retry")
        }
        XCTAssertEqual(server.links[linkID]?.status, .revoked)
        XCTAssertNil(button("撤销链接", in: host))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secretURL.path))

        // Still failing: the retry stays available.
        XCTAssertTrue(try XCTUnwrap(button("重试清理", in: host)).press())
        settle(host)
        XCTAssertNotNil(button("重试清理", in: host))

        XCTAssertEqual(chflags(secretURL.path, 0), 0)
        XCTAssertTrue(try XCTUnwrap(button("重试清理", in: host)).press())
        XCTAssertTrue(wait(host, until: { self.button("重试清理", in: host) == nil }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secretURL.path))
        XCTAssertEqual(deleteCount, 1, "retrying the cleanup must not contact the server")
    }

    func testReadFailureAfterRevokeIsNotTreatedAsMissing() throws {
        let host = try prepare()
        let path = secretURL.path
        server.revokeHook = { chmod(path, 0o000) }

        XCTAssertTrue(try XCTUnwrap(button("撤销链接", in: host)).press())
        guard wait(host, until: { self.button("重试清理", in: host) != nil }) else {
            return XCTFail("an unreadable local record was reported as cleaned up")
        }
        XCTAssertEqual(chmod(path, 0o600), 0)
        XCTAssertTrue(try XCTUnwrap(button("重试清理", in: host)).press())
        XCTAssertTrue(wait(host, until: { self.button("重试清理", in: host) == nil }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(deleteCount, 1)
    }

    /// Once the link is dead the page states the result and stops offering the link, the password or the
    /// restore steps. A failed revocation keeps all of them.
    func testDeadLinkPageReplacesTheRestoreInstructions() throws {
        let password = UUID().uuidString
        for (status, notice) in [(LocalBackupLinkServer.LinkRecord.Status.active, "链接已撤销。"),
                                 (.expired, "链接已过期或已失效。"),
                                 (.used, BackupLinkError.revokeUsed.userMessage)] {
            let host = try prepare(randomPassword: password)
            server.links[linkID]?.status = status
            func assertUsable(_ step: String) {
                let texts = labels(.staticText, in: host)
                XCTAssertTrue(texts.contains("备份链接已生成"), step)
                XCTAssertTrue(texts.contains(password), step)
                XCTAssertTrue(texts.contains { $0.contains("粘贴链接并输入密码") }, step)
                XCTAssertEqual(labels(.button, in: host).filter { $0 == "复制" }.count, 2, step)
            }
            assertUsable("created")

            server.forceStatusOnRevoke = 403
            XCTAssertTrue(try XCTUnwrap(button("撤销链接", in: host)).press())
            let failure = BackupLinkError.revokeFailed(category: "http_status_403").userMessage
            XCTAssertTrue(wait(host, until: { self.labels(.staticText, in: host).contains(failure) }))
            assertUsable("revocation failed")

            server.forceStatusOnRevoke = nil
            XCTAssertTrue(try XCTUnwrap(button("撤销链接", in: host)).press())
            XCTAssertTrue(wait(host, until: { self.labels(.staticText, in: host).contains(notice) }), notice)
            let texts = labels(.staticText, in: host)
            XCTAssertEqual(texts.filter { $0 == notice }.count, 1, notice)
            XCTAssertFalse(texts.contains("备份链接已生成"), notice)
            XCTAssertFalse(texts.contains(password), notice)
            XCTAssertFalse(texts.contains { $0.contains("粘贴链接并输入密码") }, notice)
            XCTAssertNil(button("复制", in: host), notice)
            XCTAssertNotNil(button("完成", in: host), notice)
            dispose()
        }
    }

    // MARK: reopened form

    func testReopenedFormRevokesTheLeftoverOnlyAfterConfirmation() throws {
        let host = try prepare(reopened: true)
        server.links.removeAll()

        XCTAssertTrue(try XCTUnwrap(button("撤销上次链接", in: host)).press())
        XCTAssertTrue(wait(host, until: { self.button("确认撤销", in: host) != nil }))
        XCTAssertTrue(try XCTUnwrap(button("保留", in: host)).press())
        XCTAssertTrue(wait(host, until: { self.button("撤销上次链接", in: host) != nil }))
        XCTAssertTrue(server.observedRequests.isEmpty, "opening the form or asking first must not contact the server")
        XCTAssertTrue(FileManager.default.fileExists(atPath: secretURL.path))

        // The record still cannot be written: the retry stays local.
        XCTAssertEqual(chflags(secretURL.path, UInt32(UF_IMMUTABLE)), 0)
        XCTAssertTrue(try XCTUnwrap(button("撤销上次链接", in: host)).press())
        XCTAssertTrue(wait(host, until: { self.button("确认撤销", in: host) != nil }))
        XCTAssertTrue(try XCTUnwrap(button("确认撤销", in: host)).press())
        XCTAssertTrue(wait(host, until: { self.button("重试清理", in: host) != nil }))
        XCTAssertEqual(chflags(secretURL.path, 0), 0)
        XCTAssertTrue(try XCTUnwrap(button("重试清理", in: host)).press())
        XCTAssertTrue(wait(host, until: { self.button("重试清理", in: host) == nil }))

        XCTAssertNil(button("撤销上次链接", in: host))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secretURL.path))
        XCTAssertEqual(server.observedRequests.map(\.method), ["DELETE"])
    }

    func testLinkSavedWhileTheFormIsOpenIsNotRevoked() throws {
        let host = try prepare(reopened: true)
        XCTAssertTrue(try XCTUnwrap(button("撤销上次链接", in: host)).press())
        XCTAssertTrue(wait(host, until: { self.button("确认撤销", in: host) != nil }))

        try saveRecord("Newer557Link12345678")
        let bytes = try Data(contentsOf: secretURL)
        XCTAssertTrue(try XCTUnwrap(button("确认撤销", in: host)).press())
        // The newer link needs its own confirmation.
        XCTAssertTrue(wait(host, until: { self.button("撤销上次链接", in: host) != nil }))
        XCTAssertNil(button("确认撤销", in: host))
        XCTAssertTrue(server.observedRequests.isEmpty)
        XCTAssertEqual(try Data(contentsOf: secretURL), bytes)
    }

    func testReopenedFormHidesPendingAndExpiredRecords() throws {
        for (expiresIn, pending) in [(86_400.0, true), (-60.0, false)] {
            let host = try prepare(reopened: true, expiresIn: expiresIn, pending: pending)
            XCTAssertNotNil(button("生成备份链接", in: host))
            XCTAssertNil(button("撤销上次链接", in: host))
            XCTAssertTrue(server.observedRequests.isEmpty)
            dispose()
        }
    }

    // MARK: rendering and accessibility (see Issue67OverviewGateTests)

    private func show<V: View>(_ view: V) -> NSView {
        window?.contentView = nil
        window?.close()
        setAssistiveClient(true)
        let host = NSHostingView(rootView: AnyView(view.environmentObject(model).environment(\.colorScheme, .light)))
        let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 720, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        self.window = window
        host.frame = CGRect(x: 0, y: 0, width: 720, height: 600)
        settle(host)
        return host
    }

    private func setAssistiveClient(_ on: Bool) {
        _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: on as NSNumber, with: "AXEnhancedUserInterface")
    }

    private func settle(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
    }

    private func wait(_ host: NSView, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() { return true }
            settle(host)
        }
        return condition()
    }

    private struct Control {
        let node: AnyObject
        var role: NSAccessibility.Role? { node.accessibilityRole?() }
        var label: String? { node.accessibilityLabel?() ?? node.accessibilityTitle?() }
        var children: [AnyObject] { (node.accessibilityChildren?() ?? []).map { $0 as AnyObject } }
        @discardableResult func press() -> Bool { node.accessibilityPerformPress?() ?? false }
    }

    private func labels(_ role: NSAccessibility.Role, in host: NSView) -> [String] {
        let valueSelector = NSSelectorFromString("accessibilityValue")
        var found: [String] = []
        func visit(_ control: Control, depth: Int) {
            guard depth < 40 else { return }
            if control.role == role {
                let value = role == .staticText
                    ? (control.node as? NSObject)?.perform(valueSelector)?.takeUnretainedValue() as? String : nil
                if let text = value ?? control.label { found.append(text) }
            }
            for child in control.children { visit(Control(node: child), depth: depth + 1) }
        }
        visit(Control(node: host), depth: 0)
        return found
    }

    private func button(_ label: String, in host: NSView) -> Control? {
        func visit(_ control: Control, depth: Int) -> Control? {
            guard depth < 40 else { return nil }
            if control.role == .button, control.label?.contains(label) == true { return control }
            for child in control.children {
                if let found = visit(Control(node: child), depth: depth + 1) { return found }
            }
            return nil
        }
        return visit(Control(node: host), depth: 0)
    }
}

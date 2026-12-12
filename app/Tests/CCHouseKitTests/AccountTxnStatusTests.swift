import CCHCore
import XCTest
@testable import CCHouseKit

final class AccountTxnStatusTests: XCTestCase {
    func testStatusKeepsJournalKeysAndCopySeparate() throws {
        let cases: [(AccountTxn.Kind, String, String)] = [
            (.create, "create", "正在创建账号…"),
            (.delete, "delete", "正在删除账号…"),
            (.bind, "bind", "正在切换到代理…"),
            (.reset, "reset", "正在重置账号环境…"),
            (.restart, "restart", "正在重启账号环境…"),
            (.exportBackup, "exportBackup", "正在导出备份…"),
            (.restore, "restore", "正在恢复登录态…"),
            (.configurePlugin, "configurePlugin", "正在更新扩展…"),
            (.desktopApps, "desktopApps", "正在处理桌面应用…")
        ]
        let account = try XCTUnwrap(AccountID("fixture"))
        for (kind, key, status) in cases {
            let encoded = try JSONEncoder().encode(kind)
            XCTAssertEqual(try JSONDecoder().decode(String.self, from: encoded), key)
            let permit = AccountTxn.Permit(account: account, kind: kind)
            XCTAssertEqual(permit.kind.status, status)
            XCTAssertNotEqual(permit, AccountTxn.Permit(account: account, kind: kind))
        }
    }
}

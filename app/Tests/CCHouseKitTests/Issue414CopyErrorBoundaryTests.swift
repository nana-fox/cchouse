import CCHCore
import Foundation
import XCTest
@testable import CCHouseKit

final class Issue414CopyErrorBoundaryTests: XCTestCase {
    @MainActor
    func testClaudeStatusRetryExhaustedStopsClaimingAutoRetry() {
        let rawErr = NSError(domain: "cchouse", code: 9, userInfo: [
            NSLocalizedDescriptionKey: "The operation couldn't be completed (raw_internal_error)"
        ])
        for attempt in 1...3 {
            XCTAssertNil(AccountRuntime.claudeStatusErrorMessage(attempt: attempt, error: rawErr))
        }
        for attempt in 4...7 {
            let msg = AccountRuntime.claudeStatusErrorMessage(attempt: attempt, error: rawErr)
            XCTAssertNotNil(msg)
            XCTAssertTrue(msg?.contains("稍后自动重试") == true, "\(attempt): \(String(describing: msg))")
            XCTAssertFalse(msg?.contains("Error Domain") == true)
            XCTAssertFalse(msg?.contains("raw_internal_error") == true)
        }
        let exhausted = AccountRuntime.claudeStatusErrorMessage(attempt: 8, error: rawErr)
        XCTAssertNotNil(exhausted)
        XCTAssertFalse(exhausted?.contains("稍后自动重试") == true, "attempt 8 must not lie about auto retry: \(String(describing: exhausted))")
        XCTAssertTrue(exhausted?.contains("重启环境") == true)
        XCTAssertFalse(exhausted?.contains("Error Domain") == true)
    }

    func testAccountErrorPresentationAndBackupExportErrorSanitizeRawErrors() {
        let raw = NSError(domain: "NSPOSIXErrorDomain", code: Int(ENOSPC), userInfo: [
            NSLocalizedDescriptionKey: "No space left on device"
        ])
        let accountMsg = AccountErrorPresentation.message(raw)
        XCTAssertTrue(accountMsg.contains("磁盘空间不足"), accountMsg)
        XCTAssertFalse(accountMsg.contains("NSPOSIXErrorDomain"), accountMsg)

        let exportMsg = ExportBackupSheet.exportError(raw)
        XCTAssertTrue(exportMsg.contains("磁盘空间不足"), exportMsg)
        XCTAssertFalse(exportMsg.contains("NSPOSIXErrorDomain"), exportMsg)
    }

    func testInfoPlistDeclaresZhCNLocalization() throws {
        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../Resources/Info.plist")
            .standardizedFileURL
        let data = try Data(contentsOf: plistURL)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let localizations = try XCTUnwrap(plist["CFBundleLocalizations"] as? [String])
        XCTAssertEqual(localizations, ["zh_CN"])
    }

    func testBackupDetailsAndRestoreGuidanceCopy() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let justNow = AccountBackupCoordinator.InspectedBackup.formatBackupDetails(
            createdAt: now.addingTimeInterval(-10),
            sourceAppVersion: "0.1.35",
            now: now
        )
        XCTAssertEqual(justNow, "刚刚备份 · cchouse 0.1.35")
        XCTAssertFalse(justNow.contains("备份于 刚刚"))

        let earlier = AccountBackupCoordinator.InspectedBackup.formatBackupDetails(
            createdAt: now.addingTimeInterval(-300),
            sourceAppVersion: "0.1.35",
            now: now
        )
        XCTAssertEqual(earlier, "备份于 5 分钟前 · cchouse 0.1.35")
    }
}

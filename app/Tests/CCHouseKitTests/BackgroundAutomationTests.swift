import XCTest
@testable import CCHouseKit

/// `CCH_BACKGROUND=1` (scripts/ux-live-audit.sh) only applies to an explicitly isolated data root.
final class BackgroundAutomationTests: XCTestCase {
    func testBackgroundModeNeedsFlagAndIsolatedHome() {
        XCTAssertTrue(AppDelegate.isBackgroundAutomation(environment: ["CCH_BACKGROUND": "1", "CCHOUSE_HOME": "/tmp/cch-audit"]))
        XCTAssertFalse(AppDelegate.isBackgroundAutomation(environment: [:]))
        XCTAssertFalse(AppDelegate.isBackgroundAutomation(environment: ["CCH_BACKGROUND": "1"]))
        XCTAssertFalse(AppDelegate.isBackgroundAutomation(environment: ["CCH_BACKGROUND": "1", "CCHOUSE_HOME": ""]))
        XCTAssertFalse(AppDelegate.isBackgroundAutomation(environment: ["CCH_BACKGROUND": "0", "CCHOUSE_HOME": "/tmp/cch-audit"]))
        XCTAssertFalse(AppDelegate.isBackgroundAutomation(environment: ["CCH_BACKGROUND": "true", "CCHOUSE_HOME": "/tmp/cch-audit"]))
        XCTAssertEqual(AppDelegate.backgroundKey, "CCH_BACKGROUND")
    }
}

import CCHCore
import Foundation
import XCTest
@testable import CCHouseKit

final class V014MaintenanceTests: XCTestCase {
    /// A dev build never starts the updater and reports its non-production notice.
    @MainActor
    func testDevBuildSkipsUpdateChecks() throws {
        let updater = DisabledAppUpdater(availability: .unavailable(.devBuild))
        XCTAssertFalse(updater.canCheckForUpdates)
        updater.checkForUpdates()
        XCTAssertEqual(updater.lastUnavailableNotice, MaintenanceCenter.devUpdateNotice)
        XCTAssertEqual(MaintenanceCenter.devUpdateNotice, "开发版不检查更新")
        XCTAssertFalse(DevBuild.current)
    }

    /// The dev bundle never links, repairs or removes the global `cch` (that belongs to the release).
    func testDevBuildNeverTouchesTheGlobalCch() {
        let dev = CLIInstaller.make(bundled: "/x/cchouse-dev.app/Contents/Resources/bin/cch", devBuild: true)
        XCTAssertNil(dev.bundled)
        XCTAssertEqual(dev.status, .unavailable)
        XCTAssertThrowsError(try dev.install())
        XCTAssertEqual(dev.uninstall(), [])
        let release = CLIInstaller.make(bundled: "/x/cchouse.app/Contents/Resources/bin/cch", devBuild: false)
        XCTAssertEqual(release.bundled, "/x/cchouse.app/Contents/Resources/bin/cch")
        XCTAssertEqual(release.links, [CLIInstaller.systemLink, CLIInstaller.userLink])
    }

    func testDevBuildIsRecognisedByBundleID() throws {
        XCTAssertTrue(AppDelegate.isDevBuild(bundleID: "com.cchouse.app.dev"))
        for id in ["com.cchouse.app", "com.cchouse.app.dev2", "", nil] as [String?] {
            XCTAssertFalse(AppDelegate.isDevBuild(bundleID: id), "\(String(describing: id))")
        }
        XCTAssertFalse(AppDelegate.isDevBuild(), "the test host is not the dev bundle")
        XCTAssertEqual(AppDelegate.statusTitle("2 个账号在线", dev: true), "DEV 2 个账号在线")
        XCTAssertEqual(AppDelegate.statusTitle("2 个账号在线", dev: false), "2 个账号在线")
    }

    func testDecodesOfficialIssueURLWithVersionFieldsAndZIPInstructions() throws {
        let url = MaintenanceCenter.reportIssueURL(runtimeVersion: "13.20261201.1150",
                                                   appVersion: "0.1.4", appBuild: "14")
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "github.com")
        XCTAssertEqual(components.path, "/nana-fox/cchouse/issues/new")
        XCTAssertNil(components.fragment)
        XCTAssertEqual(components.queryItems?.map(\.name), ["template", "body"])
        XCTAssertEqual(components.queryItems?.first(where: { $0.name == "template" })?.value, "bug_report.md")

        let macOS = ProcessInfo.processInfo.operatingSystemVersion
        let version = "\(macOS.majorVersion).\(macOS.minorVersion).\(macOS.patchVersion)"
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        XCTAssertEqual(try body(of: url), """
        ### 环境信息

        - App 版本：0.1.4
        - 构建号：14
        - macOS 版本：\(version)
        - 芯片架构：\(architecture)
        - 运行环境版本：13.20261201.1150

        如有需要，请通过「帮助 → 导出诊断包…」生成 ZIP，并手动附到此问题。
        """)
    }

    func testDropsEntireMalformedVersionFieldsBeforeEncoding() throws {
        let password = "Synthetic-Password-XYZ"
        let home = "/Users/example/fixture-project"
        let email = "tester@example.com"
        let publicIP = "203.0.113.42"
        let privateIP = "192.168.77.1"
        let ipv6 = "2001:db8::42"
        let credentialURL = ["https://", "tester:\(password)", "@", publicIP, "/fixture"].joined()
        let runtimeValues = [
            "13.20261201.1150 %2FUsers%2Fexample", publicIP, privateIP, ipv6, password, credentialURL
        ]
        for runtime in runtimeValues {
            let url = MaintenanceCenter.reportIssueURL(runtimeVersion: runtime,
                                                       appVersion: "0.1.4 \(home) \(email)", appBuild: "14 token=\(password)")
            let decoded = try body(of: url)
            for value in ["/Users/", "fixture-project", email, password, publicIP, privateIP, ipv6, "token=", "%2FUsers"] {
                XCTAssertFalse(decoded.localizedCaseInsensitiveContains(value), "预填正文包含合成隐私字段")
            }
            XCTAssertTrue(decoded.contains("App 版本：未知"))
            XCTAssertTrue(decoded.contains("构建号：未知"))
            XCTAssertTrue(decoded.contains("运行环境版本：未知"))
        }
    }

    private func body(of url: URL) throws -> String {
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        return try XCTUnwrap(components.queryItems?.first(where: { $0.name == "body" })?.value)
    }
}

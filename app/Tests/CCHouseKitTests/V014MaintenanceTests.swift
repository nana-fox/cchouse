import CCHCore
import Foundation
import XCTest
@testable import CCHouseKit

final class V014MaintenanceTests: XCTestCase {
    /// A dev build never checks (no request, no "已是最新" for an older or newer release): it says so.
    @MainActor
    func testDevBuildSkipsUpdateChecks() throws {
        let center = MaintenanceCenter(paths: CCHPaths(root: URL(fileURLWithPath: NSTemporaryDirectory())))
        center.checkForUpdates(dev: true)
        XCTAssertEqual(center.update, .failed(MaintenanceCenter.devUpdateNotice))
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

    func testGitHubLimitOpensOfficialReleasesPage() throws {
        let releases = try XCTUnwrap(URL(string: "https://github.com/nana-fox/cchouse/releases/latest"))
        for field in ["x-ratelimit-remaining", "X-RaTeLiMiT-ReMaInInG"] {
            let state = UpdateChecker.evaluateResponse(try response(403, headers: [field: "0"]),
                                                       error: nil, current: "0.1.4")
            XCTAssertEqual(state, .rateLimited(releases))
            XCTAssertTrue(UpdateChecker.isOfficialPage(releases))
        }
    }

    func testOtherForbiddenResponsesStillFail() throws {
        for headers in [[:], ["X-RateLimit-Remaining": "1"], ["X-RateLimit-Remaining": "00"],
                        ["Retry-After": "invalid"], ["Retry-After": "-60"], ["Retry-After": "+60"],
                        ["X-RateLimit-Reset": "1796342460"]] {
            let state = UpdateChecker.evaluateResponse(try response(403, headers: headers), error: nil, current: "0.1.4")
            XCTAssertEqual(state, .failed("检查失败：GitHub 返回 HTTP 403"))
        }
    }

    func testTooManyRequestsIsRateLimitedRegardlessOfHeaders() throws {
        let fixtures: [([String: String], Int?)] = [
            (["X-RateLimit-Remaining": "0"], nil), (["Retry-After": "60"], 60), (["Retry-After": "0"], nil), ([:], nil)
        ]
        for (headers, seconds) in fixtures {
            let state = UpdateChecker.evaluateResponse(try response(429, headers: headers), error: nil, current: "0.1.4")
            XCTAssertEqual(state, .rateLimited(UpdateChecker.releasesPageURL, retryAfterSeconds: seconds), "\(headers)")
        }
    }

    func testForbiddenWithRetryAfterIsRateLimited() throws {
        let fixtures: [([String: String], Int?)] = [
            (["Retry-After": "60"], 60),
            (["Retry-After": "0"], nil),
            (["Retry-After": "60", "X-RateLimit-Remaining": "59"], 60)
        ]
        for (headers, seconds) in fixtures {
            let state = UpdateChecker.evaluateResponse(try response(403, headers: headers), error: nil, current: "0.1.4")
            XCTAssertEqual(state, .rateLimited(UpdateChecker.releasesPageURL, retryAfterSeconds: seconds), "\(headers)")
        }
    }

    /// Transport failures and other statuses keep 「重试」 and never show a version.
    func testNetworkAndHTTPFailures() throws {
        let offline = URLError(.notConnectedToInternet)
        XCTAssertEqual(UpdateChecker.evaluateResponse(nil, error: offline, current: "0.1.4"),
                       .failed("检查失败：\(offline.localizedDescription)"))
        XCTAssertEqual(UpdateChecker.evaluateResponse(nil, error: nil, current: "0.1.4"),
                       .failed("检查失败：GitHub 返回 HTTP 0"))
        for status in [500, 502, 503] {
            XCTAssertEqual(UpdateChecker.evaluateResponse(try response(status, headers: [:]), error: nil, current: "0.1.4"),
                           .failed("检查失败：GitHub 返回 HTTP \(status)"))
        }
    }

    func testRetryAfterHTTPDateAndResetPrecedence() throws {
        let now = Date(timeIntervalSince1970: 1_796_342_400.5) // 2026-12-04 00:00:00.5 UTC
        let fixtures: [([String: String], Int?)] = [
            (["Retry-After": "Fri, 04 Dec 2026 00:01:30 GMT", "X-RateLimit-Reset": "1796342460"], 90),
            (["Retry-After": "Fri, 04 Dec 2026 00:00:00 GMT"], nil),
            (["Retry-After": "Fri, 04 Dec 2026 00:01:30 GMT invalid"], nil),
            (["Retry-After": "invalid", "X-RateLimit-Reset": "1796342460"], nil),
            (["X-RateLimit-Reset": "1796342460"], 60),
            (["X-RateLimit-Reset": "1796342400"], nil),
            (["X-RateLimit-Reset": "invalid"], nil),
            (["X-RateLimit-Reset": "9999999999"], nil)
        ]
        for (headers, seconds) in fixtures {
            let state = UpdateChecker.evaluateResponse(try response(429, headers: headers),
                                                       error: nil, current: "0.1.4", now: now)
            XCTAssertEqual(state, .rateLimited(UpdateChecker.releasesPageURL, retryAfterSeconds: seconds), "\(headers)")
        }
        let dated = try response(403, headers: ["Retry-After": "Fri, 04 Dec 2026 00:01:30 GMT"])
        XCTAssertEqual(UpdateChecker.evaluateResponse(dated, error: nil, current: "0.1.4", now: now),
                       .rateLimited(UpdateChecker.releasesPageURL, retryAfterSeconds: 90))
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

    private func response(_ status: Int, headers: [String: String]) throws -> HTTPURLResponse {
        try XCTUnwrap(HTTPURLResponse(url: UpdateChecker.releasesPageURL, statusCode: status,
                                     httpVersion: "HTTP/1.1", headerFields: headers))
    }
}

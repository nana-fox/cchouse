import CCHCore
import Foundation
import XCTest
@testable import CCHouseKit

final class V014MaintenanceTests: XCTestCase {
    func testGitHubLimitOpensOfficialReleasesPage() throws {
        let releases = try XCTUnwrap(URL(string: "https://github.com/nana-fox/cchouse/releases/latest"))
        for field in ["x-ratelimit-remaining", "X-RaTeLiMiT-ReMaInInG"] {
            let state = UpdateChecker.evaluateResponse(nil, response: try response(403, headers: [field: "0"]),
                                                       error: nil, current: "0.1.4")
            XCTAssertEqual(state, .rateLimited(releases))
            XCTAssertTrue(UpdateChecker.isOfficialPage(releases))
        }
    }

    func testOtherForbiddenResponsesStillFail() throws {
        for headers in [[:], ["X-RateLimit-Remaining": "1"], ["X-RateLimit-Remaining": "00"]] {
            let state = UpdateChecker.evaluateResponse(nil, response: try response(403, headers: headers),
                                                       error: nil, current: "0.1.4")
            XCTAssertEqual(state, .failed("检查失败：GitHub 返回 HTTP 403"))
        }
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

    @MainActor
    func testUninstallStepsRemoveCLIBeforeQuittingApp() throws {
        let customRoot = URL(fileURLWithPath: "/tmp/cchouse-uninstall-test", isDirectory: true)
        let steps = MaintenanceCenter(paths: CCHPaths(root: customRoot)).uninstallSteps

        let closeIndex = try XCTUnwrap(steps.firstIndex { $0.contains("关闭所有账号") })
        let removeCLIIndex = try XCTUnwrap(steps.firstIndex { $0.contains("偏好设置") && $0.contains("终端命令 cch") && $0.contains("移除") })
        let quitIndex = try XCTUnwrap(steps.firstIndex { $0.contains("退出 cchouse") })
        let trashIndex = try XCTUnwrap(steps.firstIndex { $0.contains("废纸篓") })
        let dataDirIndex = try XCTUnwrap(steps.firstIndex { $0.contains(customRoot.path) })

        XCTAssertLessThan(closeIndex, quitIndex, "应先关闭所有账号再退出 App")
        XCTAssertLessThan(removeCLIIndex, quitIndex, "偏好设置里移除 CLI 必须在退出 cchouse 之前")
        XCTAssertLessThanOrEqual(quitIndex, trashIndex, "退出 cchouse 应在拖到废纸篓之前或同一步")
        XCTAssertLessThan(quitIndex, dataDirIndex, "删除数据目录应在退出 cchouse 之后")
        XCTAssertTrue(steps.contains { $0.contains("~/.local/bin/cch") && $0.contains("/usr/local/bin/cch") },
                      "应保留手动删除 CLI 软链的兜底说明")
        XCTAssertTrue(steps.contains { $0.contains("~/.cchouse") }, "应保留删除 ~/.cchouse 的步骤")
    }

    private func body(of url: URL) throws -> String {
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        return try XCTUnwrap(components.queryItems?.first(where: { $0.name == "body" })?.value)
    }

    private func response(_ status: Int, headers: [String: String]) throws -> HTTPURLResponse {
        try XCTUnwrap(HTTPURLResponse(url: UpdateChecker.latestAPI, statusCode: status,
                                     httpVersion: "HTTP/1.1", headerFields: headers))
    }
}

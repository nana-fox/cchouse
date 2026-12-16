import CCHCore
import XCTest

final class ExitRiskAdvisorTests: XCTestCase {
    func testUnsupportedRegionsMatchCaseInsensitively() {
        for code in ["CN", "cn", " hk ", "Mo", "RU", "by", "IR", "kp", "SY", "cu"] {
            let advisory = ExitRiskAdvisor.unsupportedRegionAdvisory(countryCode: code)
            XCTAssertNotNil(advisory, "expected restricted region advisory for \(code)")
            XCTAssertEqual(advisory?.kind, .unsupportedRegion)
            XCTAssertEqual(advisory?.severity, .high)
            XCTAssertTrue(advisory?.message.contains(code.trimmingCharacters(in: .whitespaces).uppercased()) == true)
        }
    }

    func testSupportedRegionsReturnNil() {
        for code in ["US", "JP", "SG", "GB", "DE", "TW", "CA", "NL", "", "   ", nil] as [String?] {
            XCTAssertNil(ExitRiskAdvisor.unsupportedRegionAdvisory(countryCode: code),
                         "expected no advisory for \(String(describing: code))")
        }
    }

    func testDatacenterISPMatchingCoversMajorProvidersWithoutResidentialFalsePositives() {
        let datacenterSamples = [
            "Amazon.com, Inc.",
            "AWS Asia Pacific",
            "Google Cloud",
            "Google LLC",
            "DigitalOcean, LLC",
            "The Constant Company, LLC (Vultr)",
            "Choopa, LLC",
            "Linode, LLC",
            "Akamai Connected Cloud",
            "Hetzner Online GmbH",
            "OVH SAS",
            "OVHcloud",
            "BandwagonHost",
            "IT7 Networks Inc",
            "DMIT Cloud Services",
            "Alibaba (US) Technology Co., Ltd.",
            "Aliyun Computing",
            "Tencent Cloud Computing",
            "Huawei Cloud Service",
            "Oracle Cloud",
            "Microsoft Corporation",
            "Microsoft Azure",
            "Contabo GmbH",
            "RackNerd LLC",
            "Hostinger International Limited",
            "BuyVM",
            "FranTech Solutions",
        ]
        for isp in datacenterSamples {
            let advisory = ExitRiskAdvisor.datacenterISPAdvisory(isp: isp)
            XCTAssertNotNil(advisory, "expected datacenter advisory for \(isp)")
            XCTAssertEqual(advisory?.kind, .datacenterISP)
            XCTAssertEqual(advisory?.severity, .medium)
            XCTAssertTrue(advisory?.message.contains(isp) == true)
        }

        let residentialSamples = [
            "Comcast Cable Communications, LLC",
            "AT&T Services, Inc.",
            "Verizon Communications",
            "NTT Communications Corporation",
            "Charter Communications",
            "Cox Communications Inc.",
            "T-Mobile USA, Inc.",
            "Google Fiber Inc.",
            "Dawson Fiber Telecom",
            "Deutsche Telekom AG",
            "SoftBank BB Corp.",
            "Singtel Fibre Broadband",
            "",
            "   ",
        ]
        for isp in residentialSamples {
            XCTAssertNil(ExitRiskAdvisor.datacenterISPAdvisory(isp: isp),
                         "residential ISP must not false-positive: \(isp)")
        }
    }

    func testCombinedWarningsOrderingAndDateFormatting() throws {
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let flaggedAt = ISO8601DateFormatter().date(from: "2026-12-01T08:30:00Z")!
        let kycRecord = FlaggedExitRecord(ip: "198.51.100.7", reason: .kyc, flaggedAt: flaggedAt)
        let probe = ProxyProbe.Result(
            ip: "198.51.100.7",
            location: "Hong Kong",
            isp: "DigitalOcean, LLC",
            latencyMs: 95,
            countryCode: "hk"
        )

        let advisories = ExitRiskAdvisor.evaluate(probe: probe, flaggedRecord: kycRecord, timeZone: utc)
        XCTAssertEqual(advisories.map(\.kind), [.flaggedIP, .unsupportedRegion, .datacenterISP])
        XCTAssertEqual(advisories.map(\.severity), [.high, .high, .medium])
        XCTAssertEqual(
            advisories[0].message,
            "该出口 IP 曾被标记为「已触发验证」（2026-12-01），继续复用可能触发关联风控。"
        )
        XCTAssertEqual(
            advisories[1].message,
            "当前出口地区（HK）不在常见 AI 服务支持范围内，直连可能受限或触发验证。"
        )
        XCTAssertEqual(
            advisories[2].message,
            "当前出口识别为常见机房网络（DigitalOcean, LLC），直连风险较高，建议仅用作前置中转。"
        )

        let bannedRecord = FlaggedExitRecord(ip: "198.51.100.7", reason: .banned, flaggedAt: flaggedAt)
        let bannedAdvisory = ExitRiskAdvisor.flaggedIPAdvisory(bannedRecord, timeZone: utc)
        XCTAssertEqual(
            bannedAdvisory?.message,
            "该出口 IP 曾被标记为「已封禁」（2026-12-01），继续复用可能触发关联风控。"
        )
    }

    func testCleanResidentialSupportedProbeHasNoAdvisories() {
        let probe = ProxyProbe.Result(
            ip: "203.0.113.20",
            location: "Boston, United States",
            isp: "Comcast Cable Communications, LLC",
            latencyMs: 120,
            countryCode: "US"
        )
        XCTAssertTrue(ExitRiskAdvisor.evaluate(probe: probe, flaggedRecord: nil).isEmpty)
    }

    func testEvaluateWithStoreMatchesFlaggedIP() throws {
        let root = URL(fileURLWithPath: "/tmp/cch-advisor-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FlaggedExitStore(paths: CCHPaths(root: root))
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let at = ISO8601DateFormatter().date(from: "2026-12-10T00:00:00Z")!
        try store.flag(ip: "203.0.113.88", reason: .banned, envName: "工作环境", at: at)

        let probe = ProxyProbe.Result(
            ip: "203.0.113.88",
            location: "Tokyo, Japan",
            isp: "NTT Communications",
            latencyMs: 65,
            countryCode: "JP"
        )
        let advisories = ExitRiskAdvisor.evaluate(probe: probe, store: store, timeZone: utc)
        XCTAssertEqual(advisories.count, 1)
        XCTAssertEqual(advisories[0].kind, .flaggedIP)
        XCTAssertTrue(advisories[0].message.contains("已封禁"))
        XCTAssertTrue(advisories[0].message.contains("2026-12-10"))
    }
}

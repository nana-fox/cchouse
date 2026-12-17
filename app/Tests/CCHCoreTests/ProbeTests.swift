import Darwin
import XCTest
@testable import CCHCore

final class ProbeTests: XCTestCase {
    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cch-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    /// A stand-in `cch-nethelper`: records argv/stdin, prints `stdout`, exits `code`.
    func fakeHelper(stdout: String, stderr: String = "", code: Int32 = 0) throws -> URL {
        let url = tmp.appendingPathComponent("cch-nethelper")
        let script = """
        #!/bin/sh
        echo "$@" > '\(tmp.path)/argv'
        cat > '\(tmp.path)/stdin'
        printf '%s' '\(stdout)'
        printf '%s' '\(stderr)' >&2
        exit \(code)
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        chmod(url.path, 0o755)
        return url
    }

    // MARK: exit IP via nethelper

    func testExitIPUsesNethelperProbe() throws {
        let helper = try fakeHelper(stdout: #"{"ip":"203.0.113.42","location":"Los Angeles, US","country":"US","city":"Los Angeles","isp":"AT&T","latency_ms":120}"#)
        let probe = ProxyProbe(proxy: .init(ipv4: "127.0.0.1", port: 10880, user: "u1", pass: "p1"), timeout: 3)
        let r = try probe.exitIP(helper: helper)
        XCTAssertEqual(r, .init(ip: "203.0.113.42", location: "Los Angeles, US", isp: "AT&T", latencyMs: 120))
        XCTAssertEqual(try String(contentsOf: tmp.appendingPathComponent("argv"), encoding: .utf8), "probe-exit\n")
        let req = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: tmp.appendingPathComponent("stdin"))) as? [String: Any])
        XCTAssertEqual(req["proxy"] as? String, "127.0.0.1:10880")
        XCTAssertEqual(req["timeout_ms"] as? Int, 3000)
        let auth = try XCTUnwrap(req["auth"] as? [String: String])
        XCTAssertEqual(auth, ["username": "u1", "password": "p1"])
    }

    func testExitIPWithoutAuthOmitsAuth() throws {
        let helper = try fakeHelper(stdout: #"{"ip":"198.51.100.7","location":"","isp":"","latency_ms":5}"#)
        _ = try ProxyProbe(proxy: .init(ipv4: "127.0.0.1", port: 1), timeout: 30).exitIP(helper: helper)
        let req = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: tmp.appendingPathComponent("stdin"))) as? [String: Any])
        XCTAssertNil(req["auth"])
        XCTAssertEqual(req["timeout_ms"] as? Int, 15000) // clamped to nethelper's 1..15000
    }

    func testExitIPHelperFailureIsClassified() throws {
        let helper = try fakeHelper(stdout: "", stderr: #"{"error_code":"tls_handshake_failed","message":"TLS/REALITY 握手失败"}"#, code: 1)
        let probe = ProxyProbe(proxy: .init(ipv4: "127.0.0.1", port: 1), timeout: 2)
        XCTAssertThrowsError(try probe.exitIP(helper: helper)) {
            guard case .nethelper(let f)? = $0 as? ProxyProbe.ProbeError else { return XCTFail("\($0)") }
            XCTAssertEqual(f.kind, .tlsHandshake)
            XCTAssertEqual(f.code, "tls_handshake_failed")
            XCTAssertEqual(NodeCheckReport.step(for: $0, during: .connectivity), .connectivity)
            XCTAssertEqual(NodeCheckReport.step(for: $0, during: .stableIP), .stableIP)
        }
    }

    func testLegacyTextHelperFailureMapsToDNSStep() throws {
        let helper = try fakeHelper(stdout: "", stderr: "dns_probe_failed: 无法经此 SOCKS5 节点完成 DNS 检查，请确认代理允许 TCP 53。", code: 1)
        XCTAssertThrowsError(try ProxyProbe(proxy: .init(ipv4: "127.0.0.1", port: 1), timeout: 2).exitIP(helper: helper)) {
            guard case .nethelper(let f)? = $0 as? ProxyProbe.ProbeError else { return XCTFail("\($0)") }
            XCTAssertEqual(f.kind, .dnsProbe)
            XCTAssertEqual(f.hint, "经此网络的 TCP 网址解析（53 / 443 端口）未通过，请确认网络支持 TCP 转发并能返回有效解析结果。")
            // From probe-exit (step 2) it stays on step 2: step 3 has not run.
            XCTAssertEqual(NodeCheckReport.step(for: $0, during: .stableIP), .stableIP)
            XCTAssertEqual(NodeCheckReport.step(for: $0, during: .dns), .dns)
        }
    }

    func testExitIPRejectsMalformedOutput() throws {
        let helper = try fakeHelper(stdout: #"{"status":"success","query":"1.2.3.4"}"#)
        XCTAssertThrowsError(try ProxyProbe(proxy: .init(ipv4: "127.0.0.1", port: 1)).exitIP(helper: helper)) {
            XCTAssertEqual($0 as? ProxyProbe.ProbeError, .helper("输出格式错误"))
        }
    }

    func testRuntimeProbeUsesSharedColdBudgetWithoutChangingWizardDefault() throws {
        let helper = try fakeHelper(stdout: #"{ "ip": "198.51.100.7" }"#)
        let probe = ProxyProbe(proxy: .init(ipv4: "127.0.0.1", port: 1))
        _ = try probe.run(helper: helper)
        let runtime = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: tmp.appendingPathComponent("stdin"))) as? [String: Any])
        XCTAssertEqual(runtime["timeout_ms"] as? Int, 20_000)
        _ = try probe.exitIP(helper: helper)
        let wizard = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: tmp.appendingPathComponent("stdin"))) as? [String: Any])
        XCTAssertEqual(wizard["timeout_ms"] as? Int, 10_000)
    }

    func testMissingHelperIsHardFailureNotHTTPFallback() {
        let probe = ProxyProbe(proxy: .init(ipv4: "127.0.0.1", port: 1))
        XCTAssertThrowsError(try probe.exitIP(helper: nil)) {
            let e = $0 as? ProxyProbe.ProbeError
            XCTAssertEqual(e, .helperMissing)
            XCTAssertEqual(e?.needsUserAction, true)
        }
        XCTAssertThrowsError(try probe.run(helper: nil))
    }

    func testRefusesHostnameProxy() {
        let probe = ProxyProbe(proxy: .init(ipv4: "localhost", port: 1))
        XCTAssertThrowsError(try probe.exitIP(helper: URL(fileURLWithPath: "/usr/bin/true"))) {
            XCTAssertEqual($0 as? ProxyProbe.ProbeError, .notIPv4)
        }
        XCTAssertThrowsError(try probe.dnsCheck(helper: URL(fileURLWithPath: "/usr/bin/true"))) { XCTAssertEqual($0 as? ProxyProbe.ProbeError, .notIPv4) }
    }

    func testNoPlaintextHTTPTargetsRemain() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHCore/ProxyProbe.swift").standardizedFileURL
        let text = try String(contentsOf: src, encoding: .utf8)
        XCTAssertFalse(text.contains("http://"), "exit IP must never come from plaintext HTTP")
        XCTAssertFalse(text.contains("port: 80"))
    }

    func testNoSwiftDNSReplayOrReservedCopyRemains() throws {
        let core = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/CCHCore").standardizedFileURL
        for f in try FileManager.default.contentsOfDirectory(at: core, includingPropertiesForKeys: nil) where f.pathExtension == "swift" {
            let text = try String(contentsOf: f, encoding: .utf8)
            for needle in ["func checkDNS", "enum DNSMessage", "enum ReservedIPv4", "static func build(exit", "func outbound("] {
                XCTAssertFalse(text.contains(needle), "\(f.lastPathComponent) still has \(needle)")
            }
        }
    }

    // MARK: one nethelper command per wizard step

    func testEachCheckUsesItsOwnSubcommand() throws {
        let ok = #"{"ip":"203.0.113.42","location":"","isp":"","latency_ms":9}"#
        let probe = ProxyProbe(proxy: .init(ipv4: "127.0.0.1", port: 1, user: "u", pass: "secret-pass"), timeout: 3)
        let argv = { try String(contentsOf: self.tmp.appendingPathComponent("argv"), encoding: .utf8) }
        _ = try probe.exitIP(helper: try fakeHelper(stdout: ok)); XCTAssertEqual(try argv(), "probe-exit\n")
        try probe.dnsCheck(helper: try fakeHelper(stdout: #"{"ok":true}"#)); XCTAssertEqual(try argv(), "probe-dns\n")
        _ = try probe.run(helper: try fakeHelper(stdout: ok)); XCTAssertEqual(try argv(), "probe\n")
        // Credentials only ever travel on stdin.
        XCTAssertFalse(try argv().contains("secret-pass"))
    }

    func testDNSCheckFailureIsStepThree() throws {
        let helper = try fakeHelper(stdout: "", stderr: #"{"error_code":"dns_hijack_fake_ip","message":"x"}"#, code: 1)
        XCTAssertThrowsError(try ProxyProbe(proxy: .init(ipv4: "127.0.0.1", port: 1)).dnsCheck(helper: helper)) {
            XCTAssertEqual(NodeCheckReport.step(for: $0, during: .dns), .dns)
        }
    }

    /// Step 1 must be a complete TLS session (nethelper/rustls), not a first-byte ServerHello check.
    func testNoSwiftSideTLSHeuristicRemains() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources").standardizedFileURL
        let e = try XCTUnwrap(FileManager.default.enumerator(at: src, includingPropertiesForKeys: nil))
        for case let f as URL in e where f.pathExtension == "swift" {
            let text = try String(contentsOf: f, encoding: .utf8)
            for needle in ["TLSHello", "func tlsHandshake", "clientHello(", "ServerHello"] {
                XCTAssertFalse(text.contains(needle), "\(f.lastPathComponent) still has \(needle)")
            }
        }
        let sheet = try String(contentsOf: src.appendingPathComponent("CCHouseKit/UI/NodeSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains("NodeProbeRunner(pidfileOwner: \"wizard\").run("))
        let runner = try String(contentsOf: src.appendingPathComponent("CCHouseKit/NodeProbeRunner.swift"), encoding: .utf8)
        XCTAssertTrue(runner.contains("probe.exitIP(helper: helper)"))
        XCTAssertTrue(runner.contains("probe.dnsCheck(helper: helper)"))
        XCTAssertFalse(runner.contains("probe.run("), "the runner must not mix steps through the combined probe")
    }
}

final class NetHelperFailureTests: XCTestCase {
    func f(_ s: String) -> NetHelperFailure { NetHelperFailure(stderr: Data(s.utf8)) }

    func testJSONCodesFromNethelper() {
        let cases: [(String, NetHelperFailure.Kind)] = [
            ("upstream_connect_failed", .upstreamConnect), ("tls_handshake_failed", .tlsHandshake),
            ("proxy_auth_failed", .proxyAuth), ("dns_probe_failed", .dnsProbe), ("dns_hijack_fake_ip", .dnsHijack),
            ("exit_lookup_failed", .exitLookup), ("invalid_config", .config), ("helper_io_failed", .unknown),
        ]
        for (code, kind) in cases {
            let x = f(#"{"error_code":"\#(code)","message":"中文说明"}"#)
            XCTAssertEqual(x.kind, kind, code)
            XCTAssertEqual(x.code, code)
            XCTAssertEqual(x.message, "中文说明")
            XCTAssertFalse(x.description.contains(code), "user-facing description must not expose snake_case code \(code)")
            XCTAssertTrue(x.description.contains("中文说明"))
        }
        XCTAssertEqual(f(#"{"code":"proxy_auth_failed","message":"x"}"#).kind, .proxyAuth)
    }

    func testTextFormsAndUnknownCodes() {
        XCTAssertEqual(f("dns_hijack_fake_ip: 出口或 DNS 返回了非公网地址 198.18.0.7").kind, .dnsHijack)
        XCTAssertEqual(f("reality_cert_mismatch: x").kind, .tlsHandshake) // unknown code, inferred
        XCTAssertEqual(f("proxy-only exit probe failed").kind, .exitLookup)
        XCTAssertEqual(f("REALITY: received real certificate").code, nil) // prose, not a code
        XCTAssertEqual(f("").kind, .unknown)
        XCTAssertEqual(NetHelperFailure(stderr: Data(), status: 3).message, "cch-nethelper 退出码 3")
    }

    func testUserActionAndSteps() {
        XCTAssertTrue(f("dns_hijack_fake_ip: x").needsUserAction)
        XCTAssertTrue(f("proxy_auth_failed: x").needsUserAction)
        XCTAssertFalse(f("upstream_connect_failed: x").needsUserAction)
        let steps: [(String, NodeCheckStep)] = [
            ("upstream_connect_failed", .connectivity), ("tls_handshake_failed", .connectivity),
            ("proxy_auth_failed", .connectivity), ("dns_probe_failed", .connectivity), ("dns_hijack_fake_ip", .stableIP),
            ("exit_lookup_failed", .stableIP),
        ]
        // Step 1's probe-exit: chain failures stay on step 1; an HTTP-level lookup failure means TLS
        // completed, so it is step 2's.
        for (code, step) in steps {
            XCTAssertEqual(NodeCheckReport.step(for: ProxyProbe.ProbeError.nethelper(f("\(code): x")), during: .connectivity), step, code)
        }
        // Later steps own their failures (step 1 already passed for real).
        XCTAssertEqual(NodeCheckReport.step(for: ProxyProbe.ProbeError.nethelper(f("upstream_connect_failed: x")), during: .stableIP), .stableIP)
        // probe-exit answering with a reserved exit (fake-ip) is the 出口 IP row, never the unrun DNS row.
        for during in [NodeCheckStep.connectivity, .stableIP] {
            XCTAssertEqual(NodeCheckReport.step(for: ProxyProbe.ProbeError.nethelper(f("dns_hijack_fake_ip: x")), during: during), .stableIP)
        }
        XCTAssertEqual(NodeCheckReport.step(for: ProxyProbe.ProbeError.nethelper(f("dns_hijack_fake_ip: x")), during: .dns), .dns)
    }
}

final class NodeCheckReportTests: XCTestCase {
    func testFailedRowRedAndOthersNotRunNeverWaiting() {
        let s = NodeCheckReport.states([.ok("120ms"), .running, .running], failedAt: .dns, label: "DNS 被劫持")
        XCTAssertEqual(s, [.ok("120ms"), .notRun, .failed("DNS 被劫持")])
        let t = NodeCheckReport.states([.running, .waiting, .waiting], failedAt: .connectivity, label: "不可达")
        XCTAssertEqual(t, [.failed("不可达"), .notRun, .notRun])
        XCTAssertFalse(t.contains(.waiting))
        XCTAssertEqual(NodeCheckState.notRun.label, "未执行")
        // A probe-time upstream failure re-attributes to step 1 even though it had passed.
        let u = NodeCheckReport.states([.ok("1ms"), .running, .running], failedAt: .connectivity, label: "连接节点失败")
        XCTAssertEqual(u, [.failed("连接节点失败"), .notRun, .notRun])
    }

    func testMessageIsCompleteAndMultiline() {
        let e = ProxyProbe.ProbeError.nethelper(NetHelperFailure(stderr: Data(#"{"error_code":"tls_handshake_failed","message":"TLS/REALITY 握手失败，请检查网络地址的 SNI、证书或 REALITY 参数。"}"#.utf8)))
        let m = NodeCheckReport.message(for: e, at: .connectivity, xrayDiagnostics: ["REALITY 校验失败（收到真实证书：pbk/sni/sid 不匹配或被重定向）"])
        XCTAssertTrue(m.hasPrefix("「连接网络」未通过："))
        XCTAssertFalse(m.contains("tls_handshake_failed"))
        XCTAssertTrue(m.contains("TLS/REALITY 握手失败"))
        XCTAssertTrue(m.contains("\n详细原因：REALITY"))
    }

    /// Xray answers CONNECT before dialing: a closed stream plus a REALITY category is a handshake failure.
    func testXrayHandshakeEvidenceRefinesUpstreamFailure() {
        let up = ProxyProbe.ProbeError.nethelper(NetHelperFailure(stderr: Data(#"{"error_code":"upstream_connect_failed","message":"无法连接远端"}"#.utf8)))
        let r = NodeCheckReport.refine(up, xrayFailures: ["REALITY 校验失败（收到真实证书：pbk/sni/sid 不匹配或被重定向）"])
        guard case .nethelper(let f)? = r as? ProxyProbe.ProbeError else { return XCTFail() }
        XCTAssertEqual(f.kind, .tlsHandshake); XCTAssertEqual(f.code, "tls_handshake_failed")
        XCTAssertEqual(NodeCheckReport.step(for: r, during: .connectivity), .connectivity)
        // No handshake evidence → unchanged.
        guard case .nethelper(let g)? = NodeCheckReport.refine(up, xrayFailures: ["连接节点失败"]) as? ProxyProbe.ProbeError else { return XCTFail() }
        XCTAssertEqual(g.kind, .upstreamConnect)
    }

    func testConfirmedRealityValidationFailureFromXrayLogs() throws {
        let logLines = [
            "[Error] app/proxyman/outbound: failed to process outbound traffic > transport/internet/reality: received real certificate from fallback host",
            "[Warning] transport/internet/reality: processed invalid connection",
        ]
        for line in logLines {
            let category = try XCTUnwrap(XrayDiagnostics.category(of: line))
            XCTAssertEqual(category, XrayDiagnostics.realityValidationFailureLabel)
            XCTAssertTrue(XrayDiagnostics.tlsOrAuthFailureLabels.contains(category))

            let up = ProxyProbe.ProbeError.nethelper(NetHelperFailure(stderr: Data(#"{"error_code":"upstream_connect_failed","message":"无法连接远端"}"#.utf8)))
            let refined = NodeCheckReport.refine(up, xrayFailures: [category])
            guard case .nethelper(let failure)? = refined as? ProxyProbe.ProbeError else {
                return XCTFail("Expected refined nethelper failure")
            }
            XCTAssertEqual(failure.kind, .tlsHandshake)
            XCTAssertEqual(failure.code, "tls_handshake_failed")
            XCTAssertEqual(NodeCheckReport.step(for: refined, during: .connectivity), .connectivity)

            let rendered = NodeCheckReport.message(for: refined, at: .connectivity, xrayDiagnostics: [category])
            XCTAssertTrue(rendered.contains("pbk"))
            XCTAssertTrue(rendered.contains("sni"))
            XCTAssertTrue(rendered.contains("sid"))
            XCTAssertTrue(rendered.contains("重定向"))
            XCTAssertTrue(rendered.contains("fp"))
            XCTAssertTrue(rendered.contains("替换"))
            XCTAssertTrue(rendered.contains("补充"))
            XCTAssertFalse(rendered.contains("无法连接远端"))
            XCTAssertFalse(rendered.contains("upstream_connect_failed"))
            XCTAssertFalse(rendered.contains("pbk/sni/sid 不匹配或被重定向"))
            XCTAssertFalse(rendered.contains("请核对服务端证书"))
            for hardcodedFP in ["chrome", "firefox", "safari", "hellochrome"] {
                XCTAssertFalse(rendered.lowercased().contains(hardcodedFP), "Must not hard-recommend \(hardcodedFP)")
            }
            XCTAssertTrue(rendered.contains("\n详细原因：REALITY 校验失败（收到真实证书）"))
        }
    }

    func testGeneralTLSHandshakeFailureFromXrayLogDoesNotMisreportReality() throws {
        let category = try XCTUnwrap(XrayDiagnostics.category(of: "[Error] transport/internet/tls: failed to verify certificate: x509: certificate signed by unknown authority"))
        XCTAssertEqual(category, "TLS/REALITY 握手失败")

        let up = ProxyProbe.ProbeError.nethelper(NetHelperFailure(stderr: Data(#"{"error_code":"upstream_connect_failed","message":"无法连接远端"}"#.utf8)))
        let refined = NodeCheckReport.refine(up, xrayFailures: [category])
        guard case .nethelper(let failure)? = refined as? ProxyProbe.ProbeError else {
            return XCTFail("Expected refined nethelper failure")
        }
        XCTAssertEqual(failure.kind, .tlsHandshake)
        XCTAssertEqual(failure.code, "tls_handshake_failed")

        let rendered = NodeCheckReport.message(for: refined, at: .connectivity, xrayDiagnostics: [category])
        XCTAssertFalse(rendered.contains("无法连接远端"))
        XCTAssertFalse(rendered.contains("收到真实证书"))
        XCTAssertFalse(rendered.contains("REALITY 校验未通过"))
        XCTAssertTrue(rendered.contains("请核对服务端证书、SNI 或连接是否被拦截"))
        XCTAssertTrue(rendered.contains("若使用 VLESS REALITY"))
        for hardcodedFP in ["chrome", "firefox", "safari", "hellochrome"] {
            XCTAssertFalse(rendered.lowercased().contains(hardcodedFP), "Must not hard-recommend \(hardcodedFP)")
        }
    }

    func testSecondRefineUpgradesGeneralTLSToConfirmedRealityValidation() throws {
        let generalCategory = try XCTUnwrap(XrayDiagnostics.category(of: "[Error] transport/internet/tls: handshake failed"))
        let realityCategory = try XCTUnwrap(XrayDiagnostics.category(of: "[Error] transport/internet/reality: received real certificate from fallback host"))
        let up = ProxyProbe.ProbeError.nethelper(NetHelperFailure(stderr: Data(#"{"error_code":"upstream_connect_failed","message":"无法连接远端"}"#.utf8)))

        let first = NodeCheckReport.refine(up, xrayFailures: [generalCategory])
        guard case .nethelper(let firstFailure)? = first as? ProxyProbe.ProbeError else {
            return XCTFail("Expected nethelper failure after first refine")
        }
        XCTAssertEqual(firstFailure.kind, .tlsHandshake)
        XCTAssertEqual(firstFailure.code, "tls_handshake_failed")
        XCTAssertNotEqual(firstFailure.message, NetHelperFailure.realityValidationMessage)

        let second = NodeCheckReport.refine(first, xrayFailures: [generalCategory, realityCategory])
        guard case .nethelper(let secondFailure)? = second as? ProxyProbe.ProbeError else {
            return XCTFail("Expected nethelper failure after second refine")
        }
        XCTAssertEqual(secondFailure.kind, .tlsHandshake)
        XCTAssertEqual(secondFailure.code, "tls_handshake_failed")
        XCTAssertEqual(secondFailure.message, NetHelperFailure.realityValidationMessage)

        // Idempotent on repeat refine.
        let third = NodeCheckReport.refine(second, xrayFailures: [generalCategory, realityCategory])
        XCTAssertEqual(third as? ProxyProbe.ProbeError, second as? ProxyProbe.ProbeError)

        let rendered = NodeCheckReport.message(for: second, at: .connectivity, xrayDiagnostics: [generalCategory, realityCategory])
        XCTAssertTrue(rendered.contains("REALITY 校验未通过，连接已阻止"))
        XCTAssertTrue(rendered.contains("fp"))
        XCTAssertTrue(rendered.contains("替换"))
        XCTAssertTrue(rendered.contains("补充"))
        XCTAssertFalse(rendered.contains("pbk/sni/sid 不匹配或被重定向"))
    }

    func testNativeTLSHandshakeFailureUpgradesWithConfirmedRealityEvidence() throws {
        let realityCategory = try XCTUnwrap(XrayDiagnostics.category(of: "[Warning] transport/internet/reality: processed invalid connection"))
        let nativeTLS = ProxyProbe.ProbeError.nethelper(NetHelperFailure(stderr: Data(#"{"error_code":"tls_handshake_failed","message":"TLS 握手失败"}"#.utf8)))

        let refined = NodeCheckReport.refine(nativeTLS, xrayFailures: [realityCategory])
        guard case .nethelper(let failure)? = refined as? ProxyProbe.ProbeError else {
            return XCTFail("Expected nethelper failure")
        }
        XCTAssertEqual(failure.kind, .tlsHandshake)
        XCTAssertEqual(failure.code, "tls_handshake_failed")
        XCTAssertEqual(failure.message, NetHelperFailure.realityValidationMessage)

        // General TLS evidence alone leaves native TLS failure unchanged.
        let generalOnly = NodeCheckReport.refine(nativeTLS, xrayFailures: ["TLS/REALITY 握手失败"])
        XCTAssertEqual(generalOnly as? ProxyProbe.ProbeError, nativeTLS)
    }
}

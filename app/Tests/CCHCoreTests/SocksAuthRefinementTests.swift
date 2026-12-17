import CCHCore
import Darwin
import Foundation
import XCTest

final class SocksAuthRefinementTests: XCTestCase {
    private var dir: URL!

    // Real Xray 26.11.9 stdout lines captured verbatim (Step 0 evidence).
    private let realAccountRejectedLine =
        "2026/12/17 11:08:57.908639 [Info] [3442359946] app/proxyman/outbound: app/proxyman/outbound: failed to process outbound traffic > proxy/socks: failed to establish connection to server > proxy/socks: server rejects account: 1"
    private let realConnectRejectedLine =
        "2026/12/17 11:08:58.341612 [Info] [3643300733] app/proxyman/outbound: app/proxyman/outbound: failed to process outbound traffic > proxy/socks: failed to establish connection to server > proxy/socks: server rejects request: 2"
    private let realAuthMethodUnsupportedLine =
        "2026/12/17 11:08:58.793046 [Info] [1846953860] app/proxyman/outbound: app/proxyman/outbound: failed to process outbound traffic > proxy/socks: failed to establish connection to server > proxy/socks: auth method not supported."

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cch-socks-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - XrayDiagnostics real Xray 26.11.9 lines & strong evidence

    func testRealXray26119LinesClassificationAndStrongEvidence() {
        XCTAssertEqual(XrayDiagnostics.category(of: realAccountRejectedLine), "上游认证失败")
        XCTAssertEqual(XrayDiagnostics.strongEvidence(of: realAccountRejectedLine), .socksAccountRejected)

        // CONNECT REP 02 must NEVER be classified as auth failure or produce strong auth evidence.
        XCTAssertEqual(XrayDiagnostics.category(of: realConnectRejectedLine), "其他错误")
        XCTAssertNotEqual(XrayDiagnostics.category(of: realConnectRejectedLine), "上游认证失败")
        XCTAssertNil(XrayDiagnostics.strongEvidence(of: realConnectRejectedLine))

        // Method 0xFF is negotiation incompatibility, distinct from password rejection.
        XCTAssertEqual(XrayDiagnostics.category(of: realAuthMethodUnsupportedLine), "代理认证方式不受支持")
        XCTAssertEqual(XrayDiagnostics.strongEvidence(of: realAuthMethodUnsupportedLine), .socksAuthMethodUnsupported)
    }

    func testStrongEvidenceRejectsBroadAuthInboundZeroStatusAndMixedTLS() {
        let nonMatchingLines = [
            // Broad auth labels must NOT produce strong outbound SOCKS evidence.
            "[Error] upstream auth failed: bad password",
            "[Error] authentication failed: invalid user",
            "2026/12/17 11:08:57.908639 [Error] app/proxyman/outbound: unauthorized",
            // Inbound context must not match outbound evidence.
            "2026/12/17 11:08:57.908639 [Info] [1] app/proxyman/inbound: failed > proxy/socks: server rejects account: 1",
            "2026/12/17 11:08:57.908639 [Info] [1] app/proxyman/inbound: app/proxyman/outbound: failed > proxy/socks: server rejects account: 1",
            // Non-SOCKS outbound must not match.
            "2026/12/17 11:08:57.908639 [Info] [1] app/proxyman/outbound: failed > proxy/vless: server rejects account: 1",
            // Zero, negative, non-numeric, or trailing garbage status must not match.
            "2026/12/17 11:08:57.908639 [Info] [1] app/proxyman/outbound: failed > proxy/socks: server rejects account: 0",
            "2026/12/17 11:08:57.908639 [Info] [1] app/proxyman/outbound: failed > proxy/socks: server rejects account: 00",
            "2026/12/17 11:08:57.908639 [Info] [1] app/proxyman/outbound: failed > proxy/socks: server rejects account: -1",
            "2026/12/17 11:08:57.908639 [Info] [1] app/proxyman/outbound: failed > proxy/socks: server rejects account: abc",
            "2026/12/17 11:08:57.908639 [Info] [1] app/proxyman/outbound: failed > proxy/socks: server rejects account: 1 extra",
            // Missing error marker (e.g. routine Info line).
            "2026/12/17 11:08:57.908639 [Info] [1] app/proxyman/outbound: proxy/socks: server rejects account: 1",
            // Missing trailing dot on auth method not supported.
            "2026/12/17 11:08:58.793046 [Info] [1] app/proxyman/outbound: failed > proxy/socks: auth method not supported",
            // Mixed TLS/REALITY markers on the same line must not produce strong SOCKS evidence.
            "2026/12/17 11:08:57.908639 [Info] [1] app/proxyman/outbound: failed > tls handshake > proxy/socks: server rejects account: 1",
            "2026/12/17 11:08:57.908639 [Info] [1] app/proxyman/outbound: failed > reality > proxy/socks: auth method not supported.",
        ]
        for line in nonMatchingLines {
            XCTAssertNil(XrayDiagnostics.strongEvidence(of: line), "Should not produce strong evidence: \(line)")
        }

        // Non-zero multi-digit status code (RFC 1929 allows 1..255) with CRLF still matches.
        let status255 = "2026/12/17 11:08:57.908639 [Info] [1] app/proxyman/outbound: failed to process outbound traffic > proxy/socks: server rejects account: 255\r\n"
        XCTAssertEqual(XrayDiagnostics.strongEvidence(of: status255), .socksAccountRejected)
    }

    func testDiagnosticLogHandlesChunkedInputDiskSanitizationAndForkIsolation() throws {
        let url = dir.appendingPathComponent("xray.log")
        let log1 = try XrayDiagnosticLog(url: url)

        // Feed the real line sliced across arbitrary chunks (including mid-phrase).
        let bytes = Array((realAccountRejectedLine + "\n").utf8)
        for idx in stride(from: 0, to: bytes.count, by: 7) {
            let end = min(idx + 7, bytes.count)
            log1.feed(Data(bytes[idx..<end]))
        }
        // Feed 5 more lines from the same child (matching the 6 concurrent requests in one probe).
        for _ in 0..<5 {
            log1.feed(Data((realAccountRejectedLine + "\n").utf8))
        }

        let snap1 = log1.snapshot
        XCTAssertEqual(snap1.failures, ["上游认证失败"])
        XCTAssertEqual(snap1.strongEvidence, [.socksAccountRejected])

        // Forking for the next child creates a fresh session ID and does not carry over strong evidence.
        let log2 = log1.forkAppending()
        XCTAssertNotEqual(log1.sessionID, log2.sessionID)
        XCTAssertEqual(log2.failures, [])
        XCTAssertEqual(log2.strongEvidence, [])

        // Unterminated tail classified on finish() also yields strong evidence.
        log2.feed(Data(realAuthMethodUnsupportedLine.utf8))
        log2.finish(status: 0)
        XCTAssertEqual(log2.failures, ["代理认证方式不受支持"])
        XCTAssertEqual(log2.strongEvidence, [.socksAuthMethodUnsupported])

        // On-disk xray.log stays strictly within XrayDiagnostics.allLabels and passes sanitizedLog without drops.
        let disk = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(disk.contains("server rejects account"))
        XCTAssertFalse(disk.contains("auth method not supported"))
        XCTAssertFalse(disk.contains("socksAccountRejected"))
        XCTAssertEqual(XrayDiagnostics.sanitizedLog(disk), disk)
        XCTAssertTrue(disk.contains("xray: 上游认证失败"))
        XCTAssertTrue(disk.contains("xray: 代理认证方式不受支持"))
    }

    // MARK: - ProxySecret.isSingleHopSOCKS5

    func testSingleHopSOCKS5DetectionCoversAliasesAndExcludesTwoHopAndOtherProtocols() {
        XCTAssertTrue(ProxySecret(exit: "socks5://user:pass@192.0.2.10:1080").isSingleHopSOCKS5)
        XCTAssertTrue(ProxySecret(exit: "socks://user:pass@192.0.2.10:1080").isSingleHopSOCKS5)
        XCTAssertTrue(ProxySecret(exit: "socks5h://user:pass@proxy.example.com:1080?dial_ip=192.0.2.10").isSingleHopSOCKS5)
        XCTAssertTrue(ProxySecret(exit: "  SOCKS5://192.0.2.10:1080  ").isSingleHopSOCKS5)
        XCTAssertTrue(ProxySecret(exit: "socks5://192.0.2.10:1080", front: "").isSingleHopSOCKS5)

        // Two-hop must never match even when exit is SOCKS5.
        XCTAssertFalse(ProxySecret(exit: "socks5://user:pass@192.0.2.10:1080", front: "vless://uuid@198.51.100.1:443").isSingleHopSOCKS5)
        XCTAssertFalse(ProxySecret(exit: "socks5://user:pass@192.0.2.10:1080", front: "socks5://198.51.100.2:1080").isSingleHopSOCKS5)

        // Other protocols and malformed links must never match.
        XCTAssertFalse(ProxySecret(exit: "vless://uuid@192.0.2.10:443?security=reality").isSingleHopSOCKS5)
        XCTAssertFalse(ProxySecret(exit: "http://user:pass@192.0.2.10:8080").isSingleHopSOCKS5)
        XCTAssertFalse(ProxySecret(exit: "trojan://pass@192.0.2.10:443").isSingleHopSOCKS5)
        XCTAssertFalse(ProxySecret(exit: "not-a-uri").isSingleHopSOCKS5)
    }

    // MARK: - NodeCheckReport.refineForRuntime

    func testRefineForRuntimeRefinesUpstreamConnectAndDNSProbeReplacingStaleMessage() {
        let upstreamErr = ProxyProbe.ProbeError.nethelper(
            NetHelperFailure(code: "upstream_connect_failed", message: "无法连接远端代理服务器", kind: .upstreamConnect)
        )
        let dnsErr = ProxyProbe.ProbeError.nethelper(
            NetHelperFailure(code: "dns_probe_failed", message: "无法经此 SOCKS5 节点完成 DNS 检查，请确认代理允许 TCP 53。", kind: .dnsProbe)
        )

        for original in [upstreamErr, dnsErr] {
            let refined = NodeCheckReport.refineForRuntime(
                original,
                xrayFailures: ["上游认证失败"],
                strongEvidence: [.socksAccountRejected]
            )
            XCTAssertEqual(refined.kind, .socksAccountRejected)
            guard case .nethelper(let failure)? = refined.error as? ProxyProbe.ProbeError else {
                return XCTFail("Expected .nethelper error")
            }
            XCTAssertEqual(failure.kind, .proxyAuth)
            XCTAssertEqual(failure.code, "proxy_auth_failed")
            XCTAssertEqual(failure.message, "代理拒绝了用户名或密码")
            XCTAssertFalse(failure.description.contains("无法连接远端"))
            XCTAssertFalse(failure.description.contains("DNS"))
            XCTAssertFalse(failure.description.contains("解析"))
            XCTAssertEqual(DiagnosticFields.errorCode(failure.description), "auth")
        }

        // Auth method unsupported maps to config incompatibility and replaces stale message.
        for original in [upstreamErr, dnsErr] {
            let refined = NodeCheckReport.refineForRuntime(
                original,
                xrayFailures: ["代理认证方式不受支持"],
                strongEvidence: [.socksAuthMethodUnsupported]
            )
            XCTAssertEqual(refined.kind, .socksAuthMethodUnsupported)
            guard case .nethelper(let failure)? = refined.error as? ProxyProbe.ProbeError else {
                return XCTFail("Expected .nethelper error")
            }
            XCTAssertEqual(failure.kind, .config)
            XCTAssertEqual(failure.code, "proxy_auth_method_unsupported")
            XCTAssertTrue(failure.needsUserAction)
            XCTAssertEqual(failure.message, "代理不支持当前认证方式")
            XCTAssertFalse(failure.description.contains("无法连接远端"))
            XCTAssertFalse(failure.description.contains("DNS"))
        }
    }

    func testRefineForRuntimePrioritizesTLSAndNeverRefinesBroadAuthOrNativeTerminals() {
        let upstreamErr = ProxyProbe.ProbeError.nethelper(
            NetHelperFailure(code: "upstream_connect_failed", message: "无法连接远端", kind: .upstreamConnect)
        )
        let dnsErr = ProxyProbe.ProbeError.nethelper(
            NetHelperFailure(code: "dns_probe_failed", message: "DNS 探测失败", kind: .dnsProbe)
        )

        // Mixed TLS/REALITY + strong SOCKS evidence: TLS wins on upstreamConnect, and dnsProbe is not counted as SOCKS auth.
        let mixedUp = NodeCheckReport.refineForRuntime(
            upstreamErr,
            xrayFailures: ["TLS/REALITY 握手失败", "上游认证失败"],
            strongEvidence: [.socksAccountRejected]
        )
        XCTAssertEqual(mixedUp.kind, .tlsHandshake)
        if case .nethelper(let f)? = mixedUp.error as? ProxyProbe.ProbeError {
            XCTAssertEqual(f.kind, .tlsHandshake)
            XCTAssertEqual(f.code, "tls_handshake_failed")
        } else {
            XCTFail("Expected .tlsHandshake")
        }

        let mixedDNS = NodeCheckReport.refineForRuntime(
            dnsErr,
            xrayFailures: ["REALITY 校验失败（收到真实证书：pbk/sni/sid 不匹配或被重定向）", "上游认证失败"],
            strongEvidence: [.socksAccountRejected]
        )
        XCTAssertEqual(mixedDNS.kind, .unchanged)
        XCTAssertEqual(mixedDNS.error as? ProxyProbe.ProbeError, dnsErr)

        // Broad "上游认证失败" label WITHOUT strong outbound evidence must stay unchanged.
        let broadOnly = NodeCheckReport.refineForRuntime(
            upstreamErr,
            xrayFailures: ["上游认证失败"],
            strongEvidence: []
        )
        XCTAssertEqual(broadOnly.kind, .unchanged)
        XCTAssertEqual(broadOnly.error as? ProxyProbe.ProbeError, upstreamErr)

        // Native terminal errors must stay untouched even if strong evidence is passed.
        let nativeErrors: [ProxyProbe.ProbeError] = [
            .nethelper(NetHelperFailure(code: "dns_hijack_fake_ip", message: "fake-ip", kind: .dnsHijack)),
            .nethelper(NetHelperFailure(code: "proxy_auth_failed", message: "native auth", kind: .proxyAuth)),
            .nethelper(NetHelperFailure(code: "invalid_config", message: "bad cfg", kind: .config)),
            .helperMissing,
            .timeout,
            .notIPv4,
        ]
        for native in nativeErrors {
            let refined = NodeCheckReport.refineForRuntime(
                native,
                xrayFailures: ["上游认证失败"],
                strongEvidence: [.socksAccountRejected]
            )
            XCTAssertEqual(refined.kind, .unchanged)
            XCTAssertEqual(refined.error as? ProxyProbe.ProbeError, native)
        }

        // Wizard's default refine(_:xrayFailures:) contract remains untouched (never converts auth labels).
        let wizardAuth = NodeCheckReport.refine(upstreamErr, xrayFailures: ["上游认证失败"])
        XCTAssertEqual(wizardAuth as? ProxyProbe.ProbeError, upstreamErr)
    }
}

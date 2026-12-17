import CCHCore
import XCTest
@testable import CCHouseKit

final class NodeWizardProbeTests: XCTestCase {
    private let endpoint = ProxyProbe.Endpoint(ipv4: "127.0.0.1", port: 1)

    func testWizardUsesFifteenSecondsAndRuntimeSharesTwentySeconds() throws {
        try withHelper(replies: ["ok", "ok", "ok", "upstream_connect_failed", "ok"]) { helper, calls in
            let wizard = NodeProbeRunner.probe(for: endpoint)
            _ = try NodeProbeRunner.checkConnectivity(probe: wizard, helper: helper)
            _ = try wizard.exitIP(helper: helper)
            try wizard.dnsCheck(helper: helper)
            XCTAssertThrowsError(try ProxyProbe(proxy: endpoint).run(helper: helper))
            let actual = try readCalls(calls)
            XCTAssertEqual(actual.map(\.command), ["probe-exit", "probe-exit", "probe-dns", "probe"])
            XCTAssertEqual(actual.map(\.timeout), [15_000, 15_000, 15_000, 20_000])
        }
    }

    func testWizardRetriesOnlyExactUpstreamConnectFailureAndOnlyOnce() throws {
        let upstream = "upstream_connect_failed"
        let cases: [(replies: [String], diagnostics: [String], finalCode: String?, attempts: Int)] = [
            ([upstream, "ok"], [], nil, 2),
            ([upstream, upstream], [], upstream, 2),
            ([upstream, "proxy_auth_failed"], [], "proxy_auth_failed", 2),
            (["proxy_auth_failed"], [], "proxy_auth_failed", 1),
            (["tls_handshake_failed"], [], "tls_handshake_failed", 1),
            (["dns_hijack_fake_ip"], [], "dns_hijack_fake_ip", 1),
            (["upstream_unreachable"], [], "upstream_unreachable", 1),
            ([upstream], ["TLS handshake failed"], "tls_handshake_failed", 1),
            ([upstream], [XrayDiagnostics.realityValidationFailureLabel], "tls_handshake_failed", 1),
        ]
        for scenario in cases {
            try withHelper(replies: scenario.replies) { helper, calls in
                let result = Result {
                    try NodeProbeRunner.checkConnectivity(probe: NodeProbeRunner.probe(for: endpoint), helper: helper,
                                                     xrayDiagnostics: { scenario.diagnostics })
                }
                switch result {
                case .success(let probe):
                    XCTAssertNil(scenario.finalCode)
                    XCTAssertEqual(probe.ip, "203.0.113.42")
                case .failure(let error):
                    guard case .nethelper(let failure)? = error as? ProxyProbe.ProbeError else {
                        return XCTFail("Unexpected probe error: \(error)")
                    }
                    XCTAssertEqual(failure.code, scenario.finalCode, "\(scenario.replies)")
                }
                let actual = try readCalls(calls)
                XCTAssertEqual(actual.map(\.command), Array(repeating: "probe-exit", count: scenario.attempts))
                XCTAssertEqual(actual.map(\.timeout), Array(repeating: 15_000, count: scenario.attempts))
            }
        }
    }

    @MainActor
    func testRunnerReturnsWorstLatencyAndKeepsTheFirstProbeInTheConnectivityRow() async throws {
        for samples in [[2700, 100, 200], [100, 2700, 200], [100, 200, 2700]] {
            let (helper, calls) = try makeHelper(replies: samples.map(String.init) + ["ok"])
            let root = helper.deletingLastPathComponent()
            defer { try? FileManager.default.removeItem(at: root) }
            var rows: [NodeCheckState] = [.running, .waiting, .waiting]
            let result = try await NodeProbeRunner(pidfileOwner: "wizard").run(
                secret: .init(exit: "socks5://192.0.2.10:1080"), runDir: root, helper: helper,
                startUpstream: startFixtureUpstream,
                onStep: { step, state in rows[step.rawValue] = state }
            )
            XCTAssertEqual(result.latencyMs, 2700)
            XCTAssertEqual(rows, [.ok("2700ms"), .ok("8.8.8.8"), .ok("正常")])
            XCTAssertEqual(try readCalls(calls).map(\.command), ["probe-exit", "probe-exit", "probe-exit", "probe-dns"])
        }
    }

    @MainActor
    func testRunnerFailureRefreshesOnlyTheDNSRow() async throws {
        let (helper, calls) = try makeHelper(replies: ["2700", "100", "200", "dns_probe_failed"])
        let root = helper.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        var rows: [NodeCheckState] = [.running, .waiting, .waiting]
        do {
            _ = try await NodeProbeRunner(pidfileOwner: "wizard").run(
                secret: .init(exit: "socks5://192.0.2.10:1080"), runDir: root, helper: helper,
                startUpstream: startFixtureUpstream,
                onStep: { step, state in rows[step.rawValue] = state }
            )
            XCTFail("Expected guest TCP DNS failure")
        } catch let failure as NodeProbeRunner.Failure {
            XCTAssertEqual(failure.step, .dns)
            XCTAssertEqual(rows, [.ok("2700ms"), .ok("8.8.8.8"), .running])
            rows = NodeCheckReport.states(rows, failedAt: failure.step, label: failure.label)
            XCTAssertEqual(rows, [.ok("2700ms"), .ok("8.8.8.8"), .failed("无法经此网络解析网址")])
        }
        XCTAssertEqual(try readCalls(calls).map(\.command), ["probe-exit", "probe-exit", "probe-exit", "probe-dns"])
    }

    private func startFixtureUpstream(_: ProxySecret, _: XraySupervisor) -> UpstreamEndpoint {
        .init(ipv4: endpoint.ipv4, port: endpoint.port)
    }

    func testRunnerStopsChildAndRemovesRunFilesWhenProbeFails() async throws {
        let (helper, calls) = try makeHelper(replies: ["proxy_auth_failed"])
        let root = helper.deletingLastPathComponent()
        let runDir = root.appendingPathComponent("run")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: runDir, withIntermediateDirectories: false)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        // Retain the supervisor so its deinit cannot substitute for the runner's cleanup.
        var supervisor: XraySupervisor?
        defer { supervisor?.stop() }

        let runner = NodeProbeRunner(pidfileOwner: "restore-probe")
        let secret = ProxySecret(exit: "socks5://192.0.2.10:1080")
        do {
            _ = try await runner.run(secret: secret, runDir: runDir, helper: helper, startUpstream: { _, xray in
                supervisor = xray
                try xray.launch(child, config: Data())
                XCTAssertTrue(child.isRunning)
                let files = try fm.contentsOfDirectory(atPath: runDir.path)
                XCTAssertTrue(files.contains { $0.hasPrefix("restore-probe-") && $0.hasSuffix("-xray.log") })
                XCTAssertTrue(files.contains { $0.hasPrefix("xray-restore-probe-") && $0.hasSuffix(".pid") })
                return .init(ipv4: endpoint.ipv4, port: endpoint.port)
            })
            XCTFail("Expected the helper to reject the proxy credentials")
        } catch let failure as NodeProbeRunner.Failure {
            XCTAssertEqual(failure.step, .connectivity)
            XCTAssertEqual(failure.label, "网络用户名或密码错误")
        }

        XCTAssertEqual(try readCalls(calls).map(\.command), ["probe-exit"])
        XCTAssertFalse(try XCTUnwrap(supervisor).isRunning)
        XCTAssertFalse(child.isRunning)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: runDir.path), [])
    }

    func testCancellingCheckStopsUpstreamAndSkipsRemainingProbes() async throws {
        let (helper, calls) = try makeHelper(replies: ["ok"])
        let root = helper.deletingLastPathComponent()
        let runDir = root.appendingPathComponent("run")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: runDir, withIntermediateDirectories: false)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]

        let task = Task {
            try await NodeProbeRunner(pidfileOwner: "wizard").run(
                secret: .init(exit: "socks5://192.0.2.10:1080"), runDir: runDir, helper: helper,
                startUpstream: { _, xray in
                    try xray.launch(child, config: Data())
                    return .init(ipv4: endpoint.ipv4, port: endpoint.port)
                }, onStep: { step, _ in
                    if step == .connectivity { withUnsafeCurrentTask { $0?.cancel() } }
                }
            )
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}

        XCTAssertEqual(try readCalls(calls).map(\.command), ["probe-exit"])
        XCTAssertFalse(child.isRunning)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: runDir.path), [])
    }

    // The test executable records the nethelper wire request and returns controlled results.
    private func withHelper(replies: [String], run: (URL, URL) throws -> Void) throws {
        let (helper, calls) = try makeHelper(replies: replies)
        defer { try? FileManager.default.removeItem(at: helper.deletingLastPathComponent()) }
        try run(helper, calls)
    }

    private func makeHelper(replies: [String]) throws -> (helper: URL, calls: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-wizard-probe-\(UUID())")
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let helper = root.appendingPathComponent("nethelper")
        let calls = root.appendingPathComponent("calls")
        let responses = replies.enumerated().map { index, reply in
            if reply == "ok" {
                return "\(index + 1)) printf '%s' '{\"ip\":\"203.0.113.42\"}'; exit 0 ;;"
            }
            if let latency = Int(reply) {
                return "\(index + 1)) printf '%s' '{\"ip\":\"8.8.8.8\",\"latency_ms\":\(latency)}'; exit 0 ;;"
            }
            return "\(index + 1)) printf '%s' '{\"error_code\":\"\(reply)\"}' >&2; exit 1 ;;"
        }.joined(separator: "\n")
        let script = """
        #!/bin/sh
        request=$(cat)
        printf '%s %s\\n' "$1" "$request" >> '\(calls.path)'
        case $(wc -l < '\(calls.path)' | tr -d ' ') in
        \(responses)
        esac
        exit 2
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        return (helper, calls)
    }

    private func readCalls(_ url: URL) throws -> [(command: String, timeout: Int)] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            let payload = try XCTUnwrap(parts.last)
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
            return (String(parts[0]), try XCTUnwrap(request["timeout_ms"] as? Int))
        }
    }
}

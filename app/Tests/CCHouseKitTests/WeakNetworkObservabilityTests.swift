import AppKit
import CCHCore
import CCHGateway
import Combine
import SwiftUI
import XCTest
@testable import CCHouseKit

final class WeakNetworkObservabilityTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cch-weaknet-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeFixedConfig(latencyMs: Int = 88) -> AccountConfig {
        let id = AccountID("wk01")!
        return AccountConfig(
            id: id,
            displayName: "测试环境",
            macAddress: "02:11:22:33:44:55",
            cpus: 2,
            memoryMiB: 2048,
            network: .fixedNode,
            proxy: .init(mode: "single", proto: "vless", endpointLabel: "VLESS · 192.0.2.10:443",
                         keychainRef: AccountConfig.keychainRef(for: id)),
            lastProbe: .init(ip: "198.51.100.42", location: "东京, 日本", isp: "Example ISP",
                             latencyMs: latencyMs, checkedAt: Date()),
            machineIdB64: "AAAA"
        )
    }

    // MARK: - DiagnosticsExporter

    func testDiagnosticsExporterIncludesCategorizedCountsWithoutLeakingSecrets() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeFixedConfig(latencyMs: 2600)
        try store.save(config)

        let secretNeedle = "super-secret-token-9988"
        let recent = XrayDiagnostics.RecentFailureSummary(
            windowSeconds: 60,
            upstreamConnectCount: 6,
            tlsOrAuthCount: 2,
            byCategory: [
                "连接上游失败": 5,
                "域名解析失败": 1,
                "上游认证失败": 2,
                // Non-allowlisted raw string must never be exported.
                "raw \(secretNeedle) https://secret.invalid": 9,
            ]
        )
        var exporter = DiagnosticsExporter(
            paths: paths,
            accounts: [.init(config: config, vmState: "running", netConnected: true,
                             lastError: nil, claudeLoggedIn: nil, claudePlan: nil,
                             recentXrayFailures: recent)],
            secretStore: .file,
            appVersion: "0.1.38",
            appBuild: "1"
        )
        exporter.routingTable = { "" }

        let out = root.appendingPathComponent("diag-out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try exporter.collect(into: out)

        let accountsData = try Data(contentsOf: out.appendingPathComponent("accounts.json"))
        let accountsText = String(decoding: accountsData, as: UTF8.self)
        XCTAssertFalse(accountsText.contains(secretNeedle))
        XCTAssertFalse(accountsText.contains("secret.invalid"))

        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: accountsData) as? [[String: Any]])
        let first = try XCTUnwrap(parsed.first)
        let recentJSON = try XCTUnwrap(first["xray_recent_failures"] as? [String: Any])
        XCTAssertEqual(recentJSON["window_seconds"] as? Int, 60)
        XCTAssertEqual(recentJSON["upstream_connect_count"] as? Int, 6)
        XCTAssertEqual(recentJSON["tls_or_auth_count"] as? Int, 2)
        XCTAssertEqual(recentJSON["high_frequency_degraded"] as? Bool, true)
        let byCategory = try XCTUnwrap(recentJSON["by_category"] as? [String: Int])
        XCTAssertEqual(byCategory, [
            "连接上游失败": 5,
            "域名解析失败": 1,
            "上游认证失败": 2,
        ])
    }

    func testDiagnosticsExporterKeepsUpstreamConnectCountsWithDegradedFalse() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeFixedConfig(latencyMs: 95)
        try store.save(config)

        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let log = try XrayDiagnosticLog(url: root.appendingPathComponent("xray-export.log"), clock: { now })
        for line in [
            "[Error] failed to dial 192.0.2.1: EOF\n",
            "[Error] failed to dial 192.0.2.2: connection reset\n",
            "[Error] failed to dial 192.0.2.3: i/o timeout\n",
            "[Error] dns lookup failed for example.invalid\n",
            "[Error] failed to open connection: timeout\n",
            "[Error] failed to dial 192.0.2.4: connection reset\n",
            "[Error] failed to dial 192.0.2.5: eof\n",
            "[Error] dns lookup failed for two.example.invalid\n",
            "[Error] failed to dial 192.0.2.6: timeout\n",
            "[Error] failed to dial 192.0.2.7: connection refused\n",
        ] {
            now = now.addingTimeInterval(1)
            log.feed(Data(line.utf8))
        }
        let recent = log.recentFailures()
        XCTAssertFalse(recent.isHighFrequencyDegraded)

        var exporter = DiagnosticsExporter(
            paths: paths,
            accounts: [.init(config: config, vmState: "running", netConnected: true,
                             lastError: nil, claudeLoggedIn: nil, claudePlan: nil,
                             recentXrayFailures: recent)],
            secretStore: .file,
            appVersion: "0.1.40",
            appBuild: "1"
        )
        exporter.routingTable = { "" }

        let out = root.appendingPathComponent("diag-upstream-only")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try exporter.collect(into: out)

        let accountsData = try Data(contentsOf: out.appendingPathComponent("accounts.json"))
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: accountsData) as? [[String: Any]])
        let recentJSON = try XCTUnwrap(parsed.first?["xray_recent_failures"] as? [String: Any])
        XCTAssertEqual(recentJSON["upstream_connect_count"] as? Int, 10)
        XCTAssertEqual(recentJSON["tls_or_auth_count"] as? Int, 0)
        XCTAssertEqual(recentJSON["high_frequency_degraded"] as? Bool, false)
        XCTAssertEqual(recentJSON["by_category"] as? [String: Int], [
            "连接上游失败": 8,
            "域名解析失败": 2,
        ])
    }

    // MARK: - AccountStatusSpec

    func testAccountStatusSpecDegradedStateAndPriority() {
        let probe = AccountConfig.Probe(ip: "198.51.100.42", location: "东京, 日本", isp: "ISP",
                                        latencyMs: 120, checkedAt: Date())

        let degraded = AccountStatusSpec.derive(vmState: .running, phase: .online, mode: .fixedNode,
                                                pendingBinding: false, probe: probe, networkDegraded: true)
        XCTAssertEqual(degraded.dot, .degraded)
        XCTAssertEqual(degraded.dot.sidebarColor, Palette.amber)
        XCTAssertEqual(degraded.dot.statusBarColor, .systemOrange)
        XCTAssertFalse(degraded.halo)
        XCTAssertEqual(degraded.short, "东京 · 连接不稳定")
        XCTAssertEqual(degraded.long, "东京 · 连接不稳定")

        // Disconnected, stopped, starting, pending, unprobed, hostDirect, offline must never become degraded.
        let disconnected = AccountStatusSpec.derive(vmState: .running, phase: .pausedDisconnected, mode: .fixedNode,
                                                    probe: probe, networkDegraded: true)
        XCTAssertEqual(disconnected.dot, .disconnected)

        let stopped = AccountStatusSpec.derive(vmState: .stopped, phase: .stopped, mode: .fixedNode,
                                               probe: probe, networkDegraded: true)
        XCTAssertEqual(stopped.dot, .neutral)

        let unprobed = AccountStatusSpec.derive(vmState: .running, phase: .online, mode: .fixedNode,
                                                probe: nil, networkDegraded: true)
        XCTAssertEqual(unprobed.dot, .neutral)

        let hostDirect = AccountStatusSpec.derive(vmState: .running, phase: .online, mode: .hostDirect,
                                                  networkDegraded: true)
        XCTAssertEqual(hostDirect.dot, .online)

        // Status bar title priority: disconnected > degraded > online > neutral.
        let online = AccountStatusSpec.derive(vmState: .running, phase: .online, mode: .fixedNode, probe: probe)
        let singleDegraded = AccountStatusSpec.statusBarTitle([("A", degraded)])
        XCTAssertEqual(singleDegraded.text, "1 个环境在线")
        XCTAssertEqual(singleDegraded.dot, .degraded)

        let mixedOnlineDegraded = AccountStatusSpec.statusBarTitle([("A", online), ("B", degraded)])
        XCTAssertEqual(mixedOnlineDegraded.text, "2 个环境在线")
        XCTAssertEqual(mixedOnlineDegraded.dot, .degraded)

        let disconnectedBeatsDegraded = AccountStatusSpec.statusBarTitle([("A", degraded), ("B", disconnected)])
        XCTAssertEqual(disconnectedBeatsDegraded.text, "B \(disconnected.short)")
        XCTAssertEqual(disconnectedBeatsDegraded.dot, .disconnected)
    }

    // MARK: - NodeCard high-latency note

    func testNodeCardHighLatencyThresholdAndGuards() {
        let normal = AccountConfig.Probe(ip: "198.51.100.42", location: "东京, 日本", isp: "ISP",
                                         latencyMs: 2499, checkedAt: Date())
        let high = AccountConfig.Probe(ip: "198.51.100.42", location: "东京, 日本", isp: "ISP",
                                       latencyMs: 2500, checkedAt: Date())

        XCTAssertNil(NodeCard.highLatencyNote(mode: .fixedNode, probe: normal, pendingBinding: false, showsDisconnect: false))
        XCTAssertEqual(NodeCard.highLatencyNote(mode: .fixedNode, probe: high, pendingBinding: false, showsDisconnect: false),
                       NodeCard.highLatencyMessage)
        XCTAssertNil(NodeCard.highLatencyNote(mode: .fixedNode, probe: high, pendingBinding: true, showsDisconnect: false))
        XCTAssertNil(NodeCard.highLatencyNote(mode: .fixedNode, probe: high, pendingBinding: false, showsDisconnect: true))
        XCTAssertNil(NodeCard.highLatencyNote(mode: .hostDirect, probe: high, pendingBinding: false, showsDisconnect: false))
        XCTAssertNil(NodeCard.highLatencyNote(mode: .offline, probe: high, pendingBinding: false, showsDisconnect: false))
    }

    // MARK: - Browser banner visibility & dismissal rules

    func testBrowserDegradedBannerPriorityRules() {
        // Active high-frequency failure on running, online fixed-node environment shows banner.
        XCTAssertTrue(BrowserChrome.showsDegradedBanner(
            vmState: .running, phase: .online, mode: .fixedNode, pendingBinding: false,
            networkDegraded: true
        ))

        // Static high latency alone (networkDegraded == false) must NEVER show the banner.
        XCTAssertFalse(BrowserChrome.showsDegradedBanner(
            vmState: .running, phase: .online, mode: .fixedNode, pendingBinding: false,
            networkDegraded: false
        ))

        // Non-running or non-online states suppress banner.
        XCTAssertFalse(BrowserChrome.showsDegradedBanner(
            vmState: .stopped, phase: .stopped, mode: .fixedNode, networkDegraded: true
        ))
        XCTAssertFalse(BrowserChrome.showsDegradedBanner(
            vmState: .starting, phase: .stopped, mode: .fixedNode, networkDegraded: true
        ))
        XCTAssertFalse(BrowserChrome.showsDegradedBanner(
            vmState: .running, phase: .pausedDisconnected, mode: .fixedNode, networkDegraded: true
        ))
        XCTAssertFalse(BrowserChrome.showsDegradedBanner(
            vmState: .running, phase: .online, mode: .hostDirect, networkDegraded: true
        ))

        // Lowest priority: disconnect scrim, startup/boot overlays, higher-priority banners, clipboard hint all suppress it.
        XCTAssertFalse(BrowserChrome.showsDegradedBanner(
            vmState: .running, phase: .online, mode: .fixedNode, networkDegraded: true, showsDisconnect: true
        ))
        XCTAssertFalse(BrowserChrome.showsDegradedBanner(
            vmState: .running, phase: .online, mode: .fixedNode, networkDegraded: true, awaitingStartup: true
        ))
        XCTAssertFalse(BrowserChrome.showsDegradedBanner(
            vmState: .running, phase: .online, mode: .fixedNode, networkDegraded: true, bootOverlayActive: true
        ))
        XCTAssertFalse(BrowserChrome.showsDegradedBanner(
            vmState: .running, phase: .online, mode: .fixedNode, networkDegraded: true, workspaceBannerActive: true
        ))
        XCTAssertFalse(BrowserChrome.showsDegradedBanner(
            vmState: .running, phase: .online, mode: .fixedNode, networkDegraded: true, clipboardPaused: true
        ))

        // Dismissed banner stays hidden.
        XCTAssertFalse(BrowserChrome.showsDegradedBanner(
            vmState: .running, phase: .online, mode: .fixedNode, networkDegraded: true, dismissed: true
        ))
    }

    @MainActor
    func testDismissalPersistsUntilNextNodeReplacement() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeFixedConfig(latencyMs: 3200)
        try store.save(config)
        let rt = AccountRuntime(config: config, store: store)

        XCTAssertFalse(rt.isDegradedNetworkBannerDismissed)
        // High latency alone must not set networkDegraded.
        XCTAssertFalse(rt.networkDegraded)

        // Dismiss for current node generation.
        rt.dismissDegradedNetworkBanner()
        XCTAssertTrue(rt.isDegradedNetworkBannerDismissed)

        // Stopping/tearing down the VM without replacing the node must NOT re-enable the dismissed banner.
        rt.teardown(error: nil)
        XCTAssertTrue(rt.isDegradedNetworkBannerDismissed)

        // Replacing the node resets dismissal so a new node can warn again if degraded.
        let secret = ProxySecret(exit: "socks5://192.0.2.20:1080")
        let node = try NodeURI.parse(secret.exit).get()
        try rt.applyNewNode(secret: secret, node: node, probe: nil)
        XCTAssertFalse(rt.isDegradedNetworkBannerDismissed)
    }

    @MainActor
    func testXraySupervisorFailuresPublishAndClearDegradedState() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeFixedConfig(latencyMs: 90)
        try store.save(config)
        let rt = AccountRuntime(config: config, store: store)
        defer { rt.teardown(error: nil) }

        // Put runtime into running + online fixedNode state.
        let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        rt.setNetConnectedForTesting(true)

        // 1) Broad upstream connect / DNS / TLS handshake noise must NOT mark runtime degraded.
        let noise = Process()
        noise.executableURL = URL(fileURLWithPath: "/bin/sh")
        noise.arguments = ["-c", """
        for i in 1 2 3 4 5 6 7 8; do
          echo "[Error] failed to dial 192.0.2.$i: connection reset"
        done
        echo "[Error] dns lookup failed for example.invalid"
        echo "[Error] reality: handshake failed"
        echo "[Warning] common/errors: tls handshake rejected"
        sleep 5
        """]
        try rt.launchXrayForTesting(noise)
        defer { noise.terminate() }

        let noiseDeadline = Date().addingTimeInterval(3)
        while rt.recentXrayFailures.byCategory["TLS/REALITY 握手失败", default: 0] < 2 && Date() < noiseDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertGreaterThanOrEqual(rt.recentXrayFailures.upstreamConnectCount, 9)
        XCTAssertEqual(rt.recentXrayFailures.byCategory["TLS/REALITY 握手失败"], 2)
        XCTAssertFalse(rt.networkDegraded, "upstream connect / DNS / broad TLS noise must not set networkDegraded")
        noise.terminate()

        // 2) Confirmed auth/config/REALITY failures mark runtime degraded and clear on markNodeReplaced/teardown.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", """
        echo "[Error] tls handshake: upstream auth failed"
        echo "[Error] upstream auth failed: invalid user"
        sleep 5
        """]
        try rt.launchXrayForTesting(p)
        defer { p.terminate() }

        let deadline = Date().addingTimeInterval(3)
        while !rt.networkDegraded && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(rt.networkDegraded, "2 confirmed auth failures must mark runtime networkDegraded")
        XCTAssertEqual(rt.accountStatus.dot, .degraded)
        XCTAssertGreaterThanOrEqual(rt.recentXrayFailures.tlsOrAuthCount, 2)

        // markNodeReplaced clears degraded state and prevents stale child latch from re-lighting it.
        rt.markNodeReplaced()
        XCTAssertFalse(rt.networkDegraded)
        rt.refreshNetworkDegraded()
        XCTAssertFalse(rt.networkDegraded)

        // Teardown keeps networkDegraded cleared.
        rt.teardown(error: nil)
        XCTAssertFalse(rt.networkDegraded)
    }

    @MainActor
    func testPreOnlineProbeFailuresResetOnConnected() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeFixedConfig(latencyMs: 90)
        try store.save(config)
        let rt = AccountRuntime(config: config, store: store)
        defer { rt.teardown(error: nil) }

        // Running VM with guest ready, but network is NOT yet connected (probe/connect phase).
        let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        let instance = try XCTUnwrap(rt.readyVM)
        XCTAssertFalse(rt.netConnected)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", """
        echo "[Error] received real certificate from fallback host"
        echo "[Error] received real certificate from fallback host"
        sleep 5
        """]
        try rt.launchXrayForTesting(p)
        defer { p.terminate() }

        let probeDeadline = Date().addingTimeInterval(3)
        while !rt.recentXrayFailures.isHighFrequencyDegraded && Date() < probeDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(rt.recentXrayFailures.isHighFrequencyDegraded, "pre-online child recorded 2 confirmed failures")
        XCTAssertFalse(rt.networkDegraded, "must stay false before .connected")

        // Gateway reports `.connected`: pre-online noise window must reset so online status starts clean.
        rt.gatewayDidArm(4, generation: rt.hostRevocation.netGate.current)
        rt.gatewayStateChanged(.connected, epoch: 4, instance: instance)

        XCTAssertTrue(rt.netConnected)
        XCTAssertEqual(rt.phase, .online)
        XCTAssertFalse(rt.networkDegraded, "pre-online failures must not trigger post-online degraded banner")
        XCTAssertFalse(rt.recentXrayFailures.isHighFrequencyDegraded)

        rt.refreshNetworkDegraded()
        XCTAssertFalse(rt.networkDegraded)
    }

    @MainActor
    func testHighLatencyNodeCardAndBrowserBannerFitCleanly() throws {
        _ = NSApplication.shared
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeFixedConfig(latencyMs: 2850)
        try store.save(config)
        let model = try AppModel(paths: paths, secrets: nil)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)

        for compact in [true, false] {
            let width: CGFloat = compact ? 410 : 620
            let host = NSHostingView(rootView: NodeCard(rt: rt, compact: compact)
                .frame(width: width)
                .environmentObject(model))
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            XCTAssertLessThanOrEqual(size.width, width + 1, "NodeCard(compact: \(compact)) must not overflow")
            XCTAssertGreaterThan(size.height, 100)
            XCTAssertLessThan(size.height, 260)
        }

        for dark in [false, true] {
            let host = NSHostingView(rootView: BrowserDegradedBanner(rt: rt)
                .frame(width: 720)
                .environmentObject(model)
                .environment(\.colorScheme, dark ? .dark : .light))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            XCTAssertLessThanOrEqual(size.width, 721, "BrowserDegradedBanner(dark: \(dark)) must fit 720pt width")
            XCTAssertGreaterThanOrEqual(size.height, 36)
            XCTAssertLessThanOrEqual(size.height, 64)
        }
    }

    // MARK: - M3c (#517) Gateway weak-network evaluator & dual-source polling

    private func makeDirectSocksConfig(latencyMs: Int = 120) -> AccountConfig {
        let id = AccountID("wk02")!
        return AccountConfig(
            id: id,
            displayName: "直连SOCKS测试",
            macAddress: "02:11:22:33:44:66",
            cpus: 2,
            memoryMiB: 2048,
            network: .fixedNode,
            proxy: .init(mode: "single", proto: "socks5", endpointLabel: "SOCKS5 · 192.0.2.30:1080",
                         keychainRef: AccountConfig.keychainRef(for: id)),
            lastProbe: .init(ip: "198.51.100.88", location: "新加坡", isp: "Example ISP",
                             latencyMs: latencyMs, checkedAt: Date()),
            machineIdB64: "AAAA"
        )
    }

    private func sample(
        seq: UInt64,
        ms: UInt64,
        trigger: Gateway.ConfirmSample.Trigger = .stall,
        hadWarm: Bool = false,
        startedCold: Bool = true,
        winner: Gateway.ConfirmSample.Winner = .cold,
        queueWaitMs: UInt32 = 0,
        firstProofMs: UInt32
    ) -> Gateway.ConfirmSample {
        Gateway.ConfirmSample(
            seq: seq,
            monotonicMs: ms,
            trigger: trigger,
            hadWarm: hadWarm,
            startedCold: startedCold,
            winner: winner,
            queueWaitMs: queueWaitMs,
            firstProofMs: firstProofMs
        )
    }

    func testGatewayWeakNetworkEvaluatorCoversAllSixStep0bScenariosAndEdgeCases() {
        // Scenario 1a & 1b: Healthy 600ms & 800ms high-RTT nodes (warm + idle rebuilds + silent warm drop).
        let healthy600 = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 28_007,
            lastAdmitMs: 1_808,
            totalRounds: 5,
            samples: [
                sample(seq: 1, ms: 6_016, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 602),
                sample(seq: 2, ms: 11_477, hadWarm: false, startedCold: true, winner: .cold, firstProofMs: 1_206),
                sample(seq: 3, ms: 16_194, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 601),
                sample(seq: 4, ms: 21_647, hadWarm: false, startedCold: true, winner: .cold, firstProofMs: 1_205),
                sample(seq: 5, ms: 26_372, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 602),
            ]
        )
        let eval1a = GatewayWeakNetworkEvaluator.evaluate(stats: healthy600, previous: nil)
        XCTAssertFalse(eval1a.state.isDegraded)
        XCTAssertEqual(eval1a.activeSlowColdCount, 0)

        let healthy800SilentDrop = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 21_853,
            lastAdmitMs: 2_407,
            totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 7_019, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 801),
                sample(seq: 2, ms: 15_284, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 4_108),
                sample(seq: 3, ms: 20_245, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 801),
            ]
        )
        let eval1b = GatewayWeakNetworkEvaluator.evaluate(stats: healthy800SilentDrop, previous: nil)
        XCTAssertFalse(eval1b.state.isDegraded)
        XCTAssertEqual(eval1b.activeSlowColdCount, 0)

        // Scenario 2: Multi-account queueing subtracted before threshold comparison.
        let queuedBurst = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 30_000,
            lastAdmitMs: 1_208,
            totalRounds: 4,
            samples: [
                sample(seq: 1, ms: 5_000, queueWaitMs: 3_500, firstProofMs: 4_306),
                sample(seq: 2, ms: 12_000, queueWaitMs: 4_500, firstProofMs: 5_307),
                sample(seq: 3, ms: 20_000, queueWaitMs: 5_000, firstProofMs: 5_805),
                sample(seq: 4, ms: 28_000, queueWaitMs: 5_500, firstProofMs: 6_308),
            ]
        )
        let eval2 = GatewayWeakNetworkEvaluator.evaluate(stats: queuedBurst, previous: nil)
        XCTAssertFalse(eval2.state.isDegraded, "queue_wait_ms must be subtracted so queued accounts never false-alarm")
        XCTAssertEqual(eval2.activeSlowColdCount, 0)

        // Scenario 3: Single-site fast_fail on healthy proxy.
        let fastFailHealthy = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 30_000,
            lastAdmitMs: 1_810,
            totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 3_522, trigger: .fastFail, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 1_205),
                sample(seq: 2, ms: 15_000, trigger: .fastFail, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 1_210),
                sample(seq: 3, ms: 25_000, trigger: .fastFail, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 1_195),
            ]
        )
        XCTAssertFalse(GatewayWeakNetworkEvaluator.evaluate(stats: fastFailHealthy, previous: nil).state.isDegraded)

        // Scenario 4: Warm wins after cold hedge (`hadWarm=true, startedCold=true, winner=.warm`).
        let warmAfterHedge = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 40_000,
            lastAdmitMs: 1_210,
            totalRounds: 4,
            samples: [
                sample(seq: 1, ms: 7_725, hadWarm: true, startedCold: true, winner: .warm, firstProofMs: 3_104),
                sample(seq: 2, ms: 16_000, hadWarm: true, startedCold: true, winner: .warm, firstProofMs: 4_800),
                sample(seq: 3, ms: 24_000, hadWarm: true, startedCold: true, winner: .warm, firstProofMs: 4_900),
                sample(seq: 4, ms: 32_000, hadWarm: true, startedCold: true, winner: .business, firstProofMs: 12_000),
            ]
        )
        let eval4 = GatewayWeakNetworkEvaluator.evaluate(stats: warmAfterHedge, previous: nil)
        XCTAssertFalse(eval4.state.isDegraded, "warm-after-hedge and business winners must never count as slow-cold degradation")
        XCTAssertEqual(eval4.activeSlowColdCount, 0)

        // Scenario 5a & 5b: Online persistently slow weak network reliably triggers degraded.
        let degraded300 = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 33_315,
            lastAdmitMs: 910,
            totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 12_224, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 8_006),
                sample(seq: 2, ms: 21_980, hadWarm: false, startedCold: true, winner: .cold, firstProofMs: 5_508),
                sample(seq: 3, ms: 31_708, hadWarm: false, startedCold: true, winner: .cold, firstProofMs: 5_507),
            ]
        )
        let eval5a = GatewayWeakNetworkEvaluator.evaluate(stats: degraded300, previous: nil)
        XCTAssertTrue(eval5a.state.isDegraded)
        XCTAssertEqual(eval5a.activeSlowColdCount, 3)
        XCTAssertNotNil(eval5a.nextWindowExpiryMs)

        let degraded800 = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 34_118,
            lastAdmitMs: 2_410,
            totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 15_227, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 9_005),
                sample(seq: 2, ms: 25_958, hadWarm: false, startedCold: true, winner: .cold, firstProofMs: 6_504),
                sample(seq: 3, ms: 34_073, trigger: .fastFail, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 6_504),
            ]
        )
        let eval5b = GatewayWeakNetworkEvaluator.evaluate(stats: degraded800, previous: nil)
        XCTAssertTrue(eval5b.state.isDegraded)
        XCTAssertEqual(eval5b.activeSlowColdCount, 3)

        // Scenario 6a: Active recovery needs 2 healthy proofs after last slow sample, advances cutoff,
        // and next poll MUST NOT immediately re-yellow on still-in-window old slow samples.
        let oneHealthy = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 37_000,
            lastAdmitMs: 910,
            totalRounds: 4,
            samples: degraded300.samples + [
                sample(seq: 4, ms: 36_122, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 303),
            ]
        )
        let evalOneHealthy = GatewayWeakNetworkEvaluator.evaluate(stats: oneHealthy, previous: eval5a.state)
        XCTAssertTrue(evalOneHealthy.state.isDegraded, "1 healthy proof alone must not prematurely clear degradation")

        let twoHealthy = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 42_177,
            lastAdmitMs: 910,
            totalRounds: 5,
            samples: oneHealthy.samples + [
                sample(seq: 5, ms: 40_548, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 302),
            ]
        )
        let evalRecovered = GatewayWeakNetworkEvaluator.evaluate(stats: twoHealthy, previous: evalOneHealthy.state)
        XCTAssertFalse(evalRecovered.state.isDegraded)
        XCTAssertEqual(evalRecovered.state.recoveredAfterSeq, 5)
        XCTAssertEqual(evalRecovered.state.recoveredAtMonotonicMs, 42_177)

        // Next poll 5s later (same generation, seq 1..3 STILL inside 180s window!): must stay green.
        let nextPollAfterRecovery = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 47_177,
            lastAdmitMs: 910,
            totalRounds: 5,
            samples: twoHealthy.samples
        )
        let evalStillGreen = GatewayWeakNetworkEvaluator.evaluate(stats: nextPollAfterRecovery, previous: evalRecovered.state)
        XCTAssertFalse(evalStillGreen.state.isDegraded, "old in-window slow samples must never re-yellow after recovery")
        XCTAssertEqual(evalStillGreen.activeSlowColdCount, 0)

        // Scenario 6b: Idle sliding-window expiry without new samples.
        let beforeExpiry = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 12_224 + 180_000,
            lastAdmitMs: 910,
            totalRounds: 3,
            samples: degraded300.samples
        )
        XCTAssertTrue(GatewayWeakNetworkEvaluator.evaluate(stats: beforeExpiry, previous: eval5a.state).state.isDegraded)

        let afterExpiry = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 12_224 + 180_001,
            lastAdmitMs: 910,
            totalRounds: 3,
            samples: degraded300.samples
        )
        let evalExpired = GatewayWeakNetworkEvaluator.evaluate(stats: afterExpiry, previous: eval5a.state)
        XCTAssertFalse(evalExpired.state.isDegraded, "oldest slow sample sliding past 180s window must clear degradation")
        XCTAssertEqual(evalExpired.activeSlowColdCount, 2)
        XCTAssertEqual(evalExpired.state.recoveredAtMonotonicMs, 12_224 + 180_001)

        // Generation switch resets cutoff and degraded state cleanly.
        let nextGen = Gateway.HealthStats(generation: 2, nowMonotonicMs: 50_000, lastAdmitMs: 900, totalRounds: 0, samples: [])
        let evalNextGen = GatewayWeakNetworkEvaluator.evaluate(stats: nextGen, previous: evalRecovered.state)
        XCTAssertEqual(evalNextGen.state.generation, 2)
        XCTAssertFalse(evalNextGen.state.isDegraded)
        XCTAssertEqual(evalNextGen.state.recoveredAfterSeq, 0)

        // P1-1: Intervening non-healthy recovery proofs (`.business`, warm-after-cold-hedge, or slow warm)
        // must reset the consecutive healthy counter to 0; only 2 strictly consecutive healthy proofs clear amber.
        let interruptedByBusiness = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 52_000,
            lastAdmitMs: 910,
            totalRounds: 6,
            samples: degraded300.samples + [
                sample(seq: 4, ms: 36_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 300),
                sample(seq: 5, ms: 42_000, hadWarm: true, startedCold: false, winner: .business, firstProofMs: 120),
                sample(seq: 6, ms: 48_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 310),
            ]
        )
        let evalInterruptedBiz = GatewayWeakNetworkEvaluator.evaluate(stats: interruptedByBusiness, previous: eval5a.state)
        XCTAssertTrue(evalInterruptedBiz.state.isDegraded, "healthy -> business -> healthy must NOT clear degraded")
        XCTAssertEqual(evalInterruptedBiz.state.recoveredAfterSeq, 0)

        let interruptedByHedgedWarm = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 64_000,
            lastAdmitMs: 910,
            totalRounds: 8,
            samples: interruptedByBusiness.samples + [
                sample(seq: 7, ms: 54_000, hadWarm: true, startedCold: true, winner: .warm, firstProofMs: 3_100),
                sample(seq: 8, ms: 60_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 295),
            ]
        )
        let evalInterruptedHedge = GatewayWeakNetworkEvaluator.evaluate(stats: interruptedByHedgedWarm, previous: evalInterruptedBiz.state)
        XCTAssertTrue(evalInterruptedHedge.state.isDegraded, "healthy -> hedged warm -> healthy must NOT clear degraded")
        XCTAssertEqual(evalInterruptedHedge.state.recoveredAfterSeq, 0)

        let interruptedBySlowWarm = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 76_000,
            lastAdmitMs: 910,
            totalRounds: 10,
            samples: interruptedByHedgedWarm.samples + [
                sample(seq: 9, ms: 66_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 2_800),
                sample(seq: 10, ms: 72_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 290),
            ]
        )
        let evalInterruptedSlowWarm = GatewayWeakNetworkEvaluator.evaluate(stats: interruptedBySlowWarm, previous: evalInterruptedHedge.state)
        XCTAssertTrue(evalInterruptedSlowWarm.state.isDegraded, "healthy -> slow warm (>2500ms) -> healthy must NOT clear degraded")
        XCTAssertEqual(evalInterruptedSlowWarm.state.recoveredAfterSeq, 0)

        // Adding a second consecutive healthy proof (seq 10 + seq 11) now clears degraded and advances cutoff.
        let consecutiveTwoHealthy = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 80_000,
            lastAdmitMs: 910,
            totalRounds: 11,
            samples: interruptedBySlowWarm.samples + [
                sample(seq: 11, ms: 78_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 280),
            ]
        )
        let evalConsecutiveRecovered = GatewayWeakNetworkEvaluator.evaluate(stats: consecutiveTwoHealthy, previous: evalInterruptedSlowWarm.state)
        XCTAssertFalse(evalConsecutiveRecovered.state.isDegraded, "2 consecutive healthy proofs must clear degraded")
        XCTAssertEqual(evalConsecutiveRecovered.state.recoveredAfterSeq, 11)
        XCTAssertEqual(evalConsecutiveRecovered.state.recoveredAtMonotonicMs, 80_000)

        // Poll-phase invariance: "3 slow -> healthy -> healthy -> business" must yield identical
        // recovery whether observed in a single batched poll or split across two polls, and stay green on next poll.
        let splitPoll1Stats = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 42_000,
            lastAdmitMs: 910,
            totalRounds: 5,
            samples: degraded300.samples + [
                sample(seq: 4, ms: 36_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 300),
                sample(seq: 5, ms: 40_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 290),
            ]
        )
        let trailingBusinessStats = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 45_000,
            lastAdmitMs: 910,
            totalRounds: 6,
            samples: splitPoll1Stats.samples + [
                sample(seq: 6, ms: 44_000, hadWarm: true, startedCold: false, winner: .business, firstProofMs: 110),
            ]
        )
        let nextPollStats = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 50_000,
            lastAdmitMs: 910,
            totalRounds: 6,
            samples: trailingBusinessStats.samples
        )

        // Split path: poll 1 sees seq 1..5 (recovers), poll 2 sees seq 1..6 (trailing business), poll 3 repeats.
        let split1 = GatewayWeakNetworkEvaluator.evaluate(stats: splitPoll1Stats, previous: eval5a.state)
        XCTAssertFalse(split1.state.isDegraded)
        let split2 = GatewayWeakNetworkEvaluator.evaluate(stats: trailingBusinessStats, previous: split1.state)
        XCTAssertFalse(split2.state.isDegraded)
        XCTAssertEqual(split2.activeSlowColdCount, 0)
        let split3 = GatewayWeakNetworkEvaluator.evaluate(stats: nextPollStats, previous: split2.state)
        XCTAssertFalse(split3.state.isDegraded)
        XCTAssertEqual(split3.activeSlowColdCount, 0)

        // Batched path: single poll sees seq 1..6 directly (healthy -> healthy -> business), poll 2 repeats.
        let batched1 = GatewayWeakNetworkEvaluator.evaluate(stats: trailingBusinessStats, previous: eval5a.state)
        XCTAssertFalse(batched1.state.isDegraded, "batched healthy -> healthy -> business must match split recovery")
        XCTAssertEqual(batched1.activeSlowColdCount, 0)
        XCTAssertEqual(batched1.state.recoveredAfterSeq, 6)
        let batched2 = GatewayWeakNetworkEvaluator.evaluate(stats: nextPollStats, previous: batched1.state)
        XCTAssertFalse(batched2.state.isDegraded, "next poll after batched recovery must remain green")
        XCTAssertEqual(batched2.activeSlowColdCount, 0)
    }

    @MainActor
    func testGatewayHealthPollingDualEntryOrderAndDirectSocksCoverage() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeDirectSocksConfig(latencyMs: 150)
        try store.save(config)

        let degradedStats = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 35_000,
            lastAdmitMs: 900,
            totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 12_000, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 8_100),
                sample(seq: 2, ms: 22_000, hadWarm: false, startedCold: true, winner: .cold, firstProofMs: 5_600),
                sample(seq: 3, ms: 32_000, hadWarm: false, startedCold: true, winner: .cold, firstProofMs: 5_700),
            ]
        )

        // Order A: `.running` first, then `.connected` (direct SOCKS5 with NO Xray process).
        do {
            let rt = AccountRuntime(config: config, store: store)
            let gw = try Gateway(callbackQueue: DispatchQueue(label: "wk-order-a")) { _ in }
            defer {
                rt.teardown(error: nil)
                gw.stop()
            }
            var fetchCalls = 0
            rt.gatewayHealthPollIntervalForTesting = 60
            rt.fetchGatewayHealthStatsForTesting = { _, done in
                fetchCalls += 1
                done(.success(degradedStats))
            }
            rt.attachGatewayForTesting(gw)
            let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
            rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
            rt.confirmGuestStartup(for: attempt, desktopReady: true)
            let instance = try XCTUnwrap(rt.readyVM)
            XCTAssertEqual(rt.gatewayHealthPollStartCountForTesting, 0, "must not poll before .connected")

            rt.gatewayDidArm(1, generation: rt.netGeneration, instance: instance)
            rt.gatewayStateChanged(.connected, epoch: 1, instance: instance)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            XCTAssertEqual(rt.gatewayHealthPollStartCountForTesting, 1)
            XCTAssertEqual(fetchCalls, 1)
            XCTAssertTrue(rt.networkDegraded, "direct SOCKS5 without Xray must trigger degraded via gateway stats")
            XCTAssertTrue(rt.gatewayNetworkDegraded)
            XCTAssertFalse(rt.xrayNetworkDegraded)

            // Idempotent re-entry must NOT start a second poll timer.
            rt.reconcileGatewayHealthPolling()
            XCTAssertEqual(rt.gatewayHealthPollStartCountForTesting, 1)
        }

        // Order B: `.connected` first while `.starting`, then `vmState` transitions to `.running`.
        do {
            let rt = AccountRuntime(config: config, store: store)
            let gw = try Gateway(callbackQueue: DispatchQueue(label: "wk-order-b")) { _ in }
            defer {
                rt.teardown(error: nil)
                gw.stop()
            }
            var pendingCompletion: (@Sendable (Result<Gateway.HealthStats, Gateway.Failure>) -> Void)?
            var fetchCalls = 0
            rt.gatewayHealthPollIntervalForTesting = 60
            rt.fetchGatewayHealthStatsForTesting = { _, done in
                fetchCalls += 1
                pendingCompletion = done
            }
            rt.attachGatewayForTesting(gw)
            let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
            let instance = try XCTUnwrap(rt.readyVM)
            XCTAssertEqual(rt.vmState, .starting)

            // Gateway connects while VM is still `.starting`.
            rt.gatewayDidArm(2, generation: rt.netGeneration, instance: instance)
            rt.gatewayStateChanged(.connected, epoch: 2, instance: instance)
            XCTAssertTrue(rt.netConnected)
            XCTAssertEqual(rt.gatewayHealthPollStartCountForTesting, 0, "must not poll while vmState == .starting")
            XCTAssertEqual(fetchCalls, 0)

            // VM transitions to `.running`: starts exactly one poll timer and one in-flight request.
            rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
            XCTAssertEqual(rt.gatewayHealthPollStartCountForTesting, 1)
            XCTAssertEqual(fetchCalls, 1)

            // While request #1 is still in flight, another poll tick MUST skip (at most 1 in-flight).
            rt.pollGatewayHealthStatsOnce()
            XCTAssertEqual(fetchCalls, 1, "busy poll must skip sample")

            pendingCompletion?(.success(degradedStats))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertTrue(rt.networkDegraded)
            XCTAssertNil(rt.gatewayHealthPollInFlight)
        }

        // Order C: Real FFI `Gateway.healthStats(deliverOn: .main)` path without test override.
        do {
            let rt = AccountRuntime(config: config, store: store)
            let gw = try Gateway(callbackQueue: DispatchQueue(label: "wk-order-c")) { _ in }
            defer {
                rt.teardown(error: nil)
                gw.stop()
            }
            rt.gatewayHealthPollIntervalForTesting = 60
            rt.attachGatewayForTesting(gw)
            let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
            rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
            rt.confirmGuestStartup(for: attempt, desktopReady: true)
            let instance = try XCTUnwrap(rt.readyVM)
            rt.gatewayDidArm(3, generation: rt.netGeneration, instance: instance)
            rt.gatewayStateChanged(.connected, epoch: 3, instance: instance)

            let deadline = Date().addingTimeInterval(3)
            while rt.gatewayWeakNetworkState == nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertNotNil(rt.gatewayWeakNetworkState, "real FFI healthStats poll must populate evaluator state")
            XCTAssertNil(rt.gatewayHealthPollInFlight)
            XCTAssertFalse(rt.networkDegraded)
        }
    }

    @MainActor
    func testLateGatewayHealthSnapshotAfterPauseReconnectIsDiscardedWithoutClearingNewInFlight() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeDirectSocksConfig(latencyMs: 120)
        try store.save(config)
        let rt = AccountRuntime(config: config, store: store)
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "wk-late-cb")) { _ in }
        defer {
            rt.teardown(error: nil)
            gw.stop()
        }

        var completions: [@Sendable (Result<Gateway.HealthStats, Gateway.Failure>) -> Void] = []
        rt.gatewayHealthPollIntervalForTesting = 60
        rt.fetchGatewayHealthStatsForTesting = { _, done in
            completions.append(done)
        }
        rt.attachGatewayForTesting(gw)
        let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        let instance = try XCTUnwrap(rt.readyVM)

        // Session 1 online -> Poll #1 in flight.
        rt.gatewayDidArm(10, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 10, instance: instance)
        XCTAssertEqual(completions.count, 1)
        let staleCompletion = completions[0]

        // Pause and reconnect into Session 2 -> Poll #2 in flight.
        rt.pauseNetwork(pauseGateway: false)
        XCTAssertNil(rt.gatewayHealthPollInFlight)
        rt.gatewayDidArm(11, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 11, instance: instance)
        XCTAssertEqual(completions.count, 2)
        let activeCompletion = completions[1]
        let activeToken = try XCTUnwrap(rt.gatewayHealthPollInFlight)

        // Late yellow snapshot arrives for Session 1: must NOT yellow Session 2 and must NOT clear Poll #2's in-flight marker.
        let staleYellow = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 35_000,
            lastAdmitMs: 900,
            totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 10_000, firstProofMs: 6_000),
                sample(seq: 2, ms: 20_000, firstProofMs: 6_000),
                sample(seq: 3, ms: 30_000, firstProofMs: 6_000),
            ]
        )
        staleCompletion(.success(staleYellow))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(rt.networkDegraded, "stale pre-reconnect snapshot must never mark new session degraded")
        XCTAssertFalse(rt.gatewayNetworkDegraded)
        XCTAssertEqual(rt.gatewayHealthPollInFlight, activeToken, "stale snapshot must never clear newer poll's in-flight token")

        // Polling again while Poll #2 is still in flight must still skip.
        rt.pollGatewayHealthStatsOnce()
        XCTAssertEqual(completions.count, 2)

        // Now deliver healthy Session 2 snapshot -> clears Poll #2's in-flight token cleanly and locks generation = 2.
        let freshHealthy = Gateway.HealthStats(generation: 2, nowMonotonicMs: 50_000, lastAdmitMs: 900, totalRounds: 0, samples: [])
        activeCompletion(.success(freshHealthy))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(rt.gatewayHealthPollInFlight)
        XCTAssertFalse(rt.networkDegraded)
        XCTAssertEqual(rt.observedGatewayStatsGeneration, 2)
        let lockedState = rt.gatewayWeakNetworkState

        // P2-1: Within the same active online session (locked to generation 2), both backwards (gen 1)
        // AND forward-jumped (gen 3) snapshots with valid poll tokens must be rejected without mutating state.
        rt.pollGatewayHealthStatsOnce()
        XCTAssertEqual(completions.count, 3)
        let backwardsYellow = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 55_000,
            lastAdmitMs: 900,
            totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 10_000, firstProofMs: 6_000),
                sample(seq: 2, ms: 20_000, firstProofMs: 6_000),
                sample(seq: 3, ms: 30_000, firstProofMs: 6_000),
            ]
        )
        completions[2](.success(backwardsYellow))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(rt.networkDegraded, "backwards generation snapshot must be discarded")
        XCTAssertEqual(rt.gatewayWeakNetworkState, lockedState)
        XCTAssertEqual(rt.observedGatewayStatsGeneration, 2)

        rt.pollGatewayHealthStatsOnce()
        XCTAssertEqual(completions.count, 4)
        let jumpedYellow = Gateway.HealthStats(
            generation: 3,
            nowMonotonicMs: 60_000,
            lastAdmitMs: 900,
            totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 10_000, firstProofMs: 6_000),
                sample(seq: 2, ms: 20_000, firstProofMs: 6_000),
                sample(seq: 3, ms: 30_000, firstProofMs: 6_000),
            ]
        )
        completions[3](.success(jumpedYellow))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(rt.networkDegraded, "jumped cross-generation snapshot must be discarded without updating state")
        XCTAssertEqual(rt.gatewayWeakNetworkState, lockedState)
        XCTAssertEqual(rt.observedGatewayStatsGeneration, 2)
    }

    @MainActor
    func testDualSourceIndependentExpiryAndPauseVsNodeReplacementDismissalMemory() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeFixedConfig(latencyMs: 110)
        try store.save(config)
        let rt = AccountRuntime(config: config, store: store)
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "wk-dual-cb")) { _ in }
        defer {
            rt.teardown(error: nil)
            gw.stop()
        }

        var nextStats = Gateway.HealthStats(generation: 1, nowMonotonicMs: 1_000, lastAdmitMs: 900, totalRounds: 0, samples: [])
        rt.gatewayHealthPollIntervalForTesting = 60
        rt.fetchGatewayHealthStatsForTesting = { _, done in
            let snap = nextStats
            done(.success(snap))
        }
        rt.attachGatewayForTesting(gw)
        let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        let instance = try XCTUnwrap(rt.readyVM)
        rt.gatewayDidArm(20, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 20, instance: instance)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(rt.networkDegraded)

        // Arm Xray confirmed-failure latch AND Gateway degraded signal simultaneously.
        let xrayProc = Process()
        xrayProc.executableURL = URL(fileURLWithPath: "/bin/sh")
        xrayProc.arguments = ["-c", """
        echo "[Error] upstream auth failed: bad password"
        echo "[Error] upstream auth failed: invalid user"
        sleep 10
        """]
        try rt.launchXrayForTesting(xrayProc)
        defer { xrayProc.terminate() }

        let xrayDeadline = Date().addingTimeInterval(3)
        while !rt.xrayNetworkDegraded && Date() < xrayDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(rt.xrayNetworkDegraded)
        XCTAssertTrue(rt.networkDegraded)

        let slowSamples = [
            sample(seq: 1, ms: 10_000, firstProofMs: 6_000),
            sample(seq: 2, ms: 20_000, firstProofMs: 6_000),
            sample(seq: 3, ms: 30_000, firstProofMs: 6_000),
        ]
        nextStats = Gateway.HealthStats(generation: 1, nowMonotonicMs: 32_000, lastAdmitMs: 900, totalRounds: 3, samples: slowSamples)
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(rt.xrayNetworkDegraded)
        XCTAssertTrue(rt.gatewayNetworkDegraded)
        XCTAssertTrue(rt.networkDegraded)

        // Direction 1: Gateway recovers while Xray latch is STILL active -> networkDegraded MUST remain true.
        nextStats = Gateway.HealthStats(
            generation: 1,
            nowMonotonicMs: 42_000,
            lastAdmitMs: 900,
            totalRounds: 5,
            samples: slowSamples + [
                sample(seq: 4, ms: 36_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 300),
                sample(seq: 5, ms: 40_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 300),
            ]
        )
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(rt.gatewayNetworkDegraded)
        XCTAssertTrue(rt.xrayNetworkDegraded)
        XCTAssertTrue(rt.networkDegraded, "gateway recovery must not wipe still-active Xray latch")

        // Re-arm gateway with 3 new slow samples after recovery cutoff (seq 6, 7, 8).
        let newSlowSamples = nextStats.samples + [
            sample(seq: 6, ms: 50_000, firstProofMs: 6_000),
            sample(seq: 7, ms: 60_000, firstProofMs: 6_000),
            sample(seq: 8, ms: 70_000, firstProofMs: 6_000),
        ]
        nextStats = Gateway.HealthStats(generation: 1, nowMonotonicMs: 72_000, lastAdmitMs: 900, totalRounds: 8, samples: newSlowSamples)
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(rt.gatewayNetworkDegraded)
        XCTAssertTrue(rt.xrayNetworkDegraded)

        // Direction 2: Xray latch clears/expires while Gateway is STILL degraded -> networkDegraded MUST remain true.
        rt.xray.resetDegradedWindow()
        rt.refreshNetworkDegraded()
        XCTAssertFalse(rt.xrayNetworkDegraded)
        XCTAssertTrue(rt.gatewayNetworkDegraded)
        XCTAssertTrue(rt.networkDegraded, "Xray expiry must not wipe still-active gateway weak-network alert")

        // User dismisses banner, then pauses network: pause clears both active alerts & stops polling,
        // but MUST preserve user dismissal memory; only markNodeReplaced clears dismissal memory.
        rt.dismissDegradedNetworkBanner()
        XCTAssertTrue(rt.isDegradedNetworkBannerDismissed)
        rt.pauseNetwork(pauseGateway: false)
        XCTAssertFalse(rt.networkDegraded)
        XCTAssertFalse(rt.xrayNetworkDegraded)
        XCTAssertFalse(rt.gatewayNetworkDegraded)
        XCTAssertNil(rt.gatewayHealthPollTimer)
        XCTAssertTrue(rt.isDegradedNetworkBannerDismissed, "pauseNetwork must NOT clear user dismissal memory")

        rt.markNodeReplaced()
        XCTAssertFalse(rt.isDegradedNetworkBannerDismissed, "markNodeReplaced must clear user dismissal memory")
    }

    // MARK: - #530 Gateway weak-network observability, event transitions & structured diagnostics

    private func readNetworkEventLabels(paths: CCHPaths, accountID: AccountID) -> [String] {
        let logURL = paths.logsDir(accountID).appendingPathComponent("network.log")
        guard let clean = NetworkEventLog.readSanitized(at: logURL) else { return [] }
        return clean
            .split(separator: "\n")
            .compactMap { line -> String? in
                let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard parts.count == 3, parts[1] == "net:" else { return nil }
                return String(parts[2])
            }
    }

    func testGatewayWeakNetworkEvaluatorBatchedVsSplitWithNewSlowAfterRecovery() {
        // Documents current evaluator contract (without altering thresholds/algorithm):
        // single generation, lastAdmitMs=600, stall, hadWarm=true, queueWaitMs=0, 12s spacing.
        // Warm-fallback threshold = clamp(2*600, 4500, 10000) + 2500 = 7000 ms.
        let three6000 = Gateway.HealthStats(
            generation: 1, nowMonotonicMs: 40_000, lastAdmitMs: 600, totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 12_000, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 6_000),
                sample(seq: 2, ms: 24_000, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 6_000),
                sample(seq: 3, ms: 36_000, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 6_000),
            ]
        )
        let eval6000 = GatewayWeakNetworkEvaluator.evaluate(stats: three6000, previous: nil)
        XCTAssertFalse(eval6000.state.isDegraded)
        XCTAssertEqual(eval6000.activeSlowColdCount, 0)

        let three4800Warm = Gateway.HealthStats(
            generation: 1, nowMonotonicMs: 40_000, lastAdmitMs: 600, totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 12_000, hadWarm: true, startedCold: true, winner: .warm, firstProofMs: 4_800),
                sample(seq: 2, ms: 24_000, hadWarm: true, startedCold: true, winner: .warm, firstProofMs: 4_800),
                sample(seq: 3, ms: 36_000, hadWarm: true, startedCold: true, winner: .warm, firstProofMs: 4_800),
            ]
        )
        let eval4800Warm = GatewayWeakNetworkEvaluator.evaluate(stats: three4800Warm, previous: nil)
        XCTAssertFalse(eval4800Warm.state.isDegraded)
        XCTAssertEqual(eval4800Warm.activeSlowColdCount, 0)

        let slow3Samples = [
            sample(seq: 1, ms: 12_000, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 7_600),
            sample(seq: 2, ms: 24_000, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 7_600),
            sample(seq: 3, ms: 36_000, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 7_600),
        ]
        let atSeq3 = Gateway.HealthStats(
            generation: 1, nowMonotonicMs: 40_000, lastAdmitMs: 600, totalRounds: 3, samples: slow3Samples
        )
        let evalSeq3 = GatewayWeakNetworkEvaluator.evaluate(stats: atSeq3, previous: nil)
        XCTAssertTrue(evalSeq3.state.isDegraded)
        XCTAssertEqual(evalSeq3.activeSlowColdCount, 3)
        XCTAssertEqual(evalSeq3.state.recoveredAfterSeq, 0)

        let atSeq5 = Gateway.HealthStats(
            generation: 1, nowMonotonicMs: 64_000, lastAdmitMs: 600, totalRounds: 5,
            samples: slow3Samples + [
                sample(seq: 4, ms: 48_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 500),
                sample(seq: 5, ms: 60_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 500),
            ]
        )
        let atSeq6 = Gateway.HealthStats(
            generation: 1, nowMonotonicMs: 76_000, lastAdmitMs: 600, totalRounds: 6,
            samples: atSeq5.samples + [
                sample(seq: 6, ms: 72_000, hadWarm: true, startedCold: true, winner: .cold, firstProofMs: 7_600),
            ]
        )

        // Split evaluation (seq 3 -> 5 -> 6): seq 5 advances cutoff to 5, so seq 6 counts as only 1 active slow.
        let splitSeq5 = GatewayWeakNetworkEvaluator.evaluate(stats: atSeq5, previous: evalSeq3.state)
        XCTAssertFalse(splitSeq5.state.isDegraded)
        XCTAssertEqual(splitSeq5.state.recoveredAfterSeq, 5)
        let splitSeq6 = GatewayWeakNetworkEvaluator.evaluate(stats: atSeq6, previous: splitSeq5.state)
        XCTAssertFalse(splitSeq6.state.isDegraded)
        XCTAssertEqual(splitSeq6.activeSlowColdCount, 1)
        XCTAssertEqual(splitSeq6.state.recoveredAfterSeq, 5)

        // Batched evaluation (seq 3 -> directly 6): evaluator scans after latest slow sample (seq 6),
        // skipping the intermediate seq 4..5 healthy pair and keeping 4 slow samples degraded.
        let batchedSeq6 = GatewayWeakNetworkEvaluator.evaluate(stats: atSeq6, previous: evalSeq3.state)
        XCTAssertTrue(batchedSeq6.state.isDegraded)
        XCTAssertEqual(batchedSeq6.activeSlowColdCount, 4)
        XCTAssertEqual(batchedSeq6.state.recoveredAfterSeq, 0)
    }

    @MainActor
    func testGatewayWeakNetworkTransitionEventLoggingExactness() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeDirectSocksConfig(latencyMs: 110)
        try store.save(config)
        let rt = AccountRuntime(config: config, store: store)
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "wk-events-cb")) { _ in }
        defer {
            rt.teardown(error: nil)
            gw.stop()
        }

        var nextStats = Gateway.HealthStats(generation: 1, nowMonotonicMs: 5_000, lastAdmitMs: 900, totalRounds: 0, samples: [])
        rt.gatewayHealthPollIntervalForTesting = 60
        rt.fetchGatewayHealthStatsForTesting = { _, done in
            let snap = nextStats
            done(.success(snap))
        }
        rt.attachGatewayForTesting(gw)
        let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        let instance = try XCTUnwrap(rt.readyVM)
        rt.gatewayDidArm(30, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 30, instance: instance)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // 1. Healthy start: only `connected`, no weak-network events.
        XCTAssertEqual(readNetworkEventLabels(paths: paths, accountID: config.id), ["connected"])

        // 2. false -> false with batched active recovery (3 slow + 2 healthy in one poll):
        //    advances cutoff to 5 without EVER fabricating gateway_weak_on / gateway_weak_off_active.
        let batchedRecovery = [
            sample(seq: 1, ms: 10_000, firstProofMs: 6_000),
            sample(seq: 2, ms: 15_000, firstProofMs: 6_000),
            sample(seq: 3, ms: 20_000, firstProofMs: 6_000),
            sample(seq: 4, ms: 25_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 300),
            sample(seq: 5, ms: 30_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 300),
        ]
        nextStats = Gateway.HealthStats(generation: 1, nowMonotonicMs: 32_000, lastAdmitMs: 900, totalRounds: 5, samples: batchedRecovery)
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(rt.gatewayNetworkDegraded)
        XCTAssertEqual(rt.gatewayWeakNetworkState?.recoveredAfterSeq, 5)
        XCTAssertEqual(readNetworkEventLabels(paths: paths, accountID: config.id), ["connected"])

        // 3. false -> true: exactly 1 `gateway_weak_on`.
        let slowRound1 = batchedRecovery + [
            sample(seq: 6, ms: 40_000, firstProofMs: 6_000),
            sample(seq: 7, ms: 50_000, firstProofMs: 6_000),
            sample(seq: 8, ms: 60_000, firstProofMs: 6_000),
        ]
        nextStats = Gateway.HealthStats(generation: 1, nowMonotonicMs: 62_000, lastAdmitMs: 900, totalRounds: 8, samples: slowRound1)
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(rt.gatewayNetworkDegraded)
        XCTAssertEqual(readNetworkEventLabels(paths: paths, accountID: config.id), ["connected", "gateway_weak_on"])

        // 4. Duplicate snapshot while already degraded: MUST NOT emit a duplicate `gateway_weak_on`.
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(readNetworkEventLabels(paths: paths, accountID: config.id), ["connected", "gateway_weak_on"])

        // 5. true -> false via active recovery (recoveredAfterSeq advances 5 -> 10): exactly 1 `gateway_weak_off_active`.
        let activeRecovered = slowRound1 + [
            sample(seq: 9, ms: 66_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 300),
            sample(seq: 10, ms: 72_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 280),
        ]
        nextStats = Gateway.HealthStats(generation: 1, nowMonotonicMs: 75_000, lastAdmitMs: 900, totalRounds: 10, samples: activeRecovered)
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(rt.gatewayNetworkDegraded)
        XCTAssertEqual(
            readNetworkEventLabels(paths: paths, accountID: config.id),
            ["connected", "gateway_weak_on", "gateway_weak_off_active"]
        )

        // Duplicate recovered poll: no extra event.
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(
            readNetworkEventLabels(paths: paths, accountID: config.id),
            ["connected", "gateway_weak_on", "gateway_weak_off_active"]
        )

        // 6. Re-degrade (false -> true), then expire by sliding window (recoveredAfterSeq unchanged):
        //    exactly 1 `gateway_weak_on` followed by 1 `gateway_weak_off_window`.
        let slowRound2 = activeRecovered + [
            sample(seq: 11, ms: 80_000, firstProofMs: 6_000),
            sample(seq: 12, ms: 90_000, firstProofMs: 6_000),
            sample(seq: 13, ms: 100_000, firstProofMs: 6_000),
        ]
        nextStats = Gateway.HealthStats(generation: 1, nowMonotonicMs: 102_000, lastAdmitMs: 900, totalRounds: 13, samples: slowRound2)
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(rt.gatewayNetworkDegraded)

        nextStats = Gateway.HealthStats(generation: 1, nowMonotonicMs: 80_000 + 180_001, lastAdmitMs: 900, totalRounds: 13, samples: slowRound2)
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(rt.gatewayNetworkDegraded)
        XCTAssertEqual(rt.gatewayWeakNetworkState?.recoveredAfterSeq, 10)
        XCTAssertEqual(
            readNetworkEventLabels(paths: paths, accountID: config.id),
            ["connected", "gateway_weak_on", "gateway_weak_off_active", "gateway_weak_on", "gateway_weak_off_window"]
        )

        // 7. Pause while NOT degraded: MUST NOT emit `gateway_weak_reset`.
        rt.pauseNetwork(pauseGateway: false)
        XCTAssertEqual(
            readNetworkEventLabels(paths: paths, accountID: config.id),
            ["connected", "gateway_weak_on", "gateway_weak_off_active", "gateway_weak_on", "gateway_weak_off_window"]
        )

        // 8. Reconnect -> degrade -> pauseNetwork while degraded -> exactly 1 `gateway_weak_reset`.
        let slowGen2 = Gateway.HealthStats(
            generation: 2, nowMonotonicMs: 40_000, lastAdmitMs: 900, totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 10_000, firstProofMs: 6_000),
                sample(seq: 2, ms: 20_000, firstProofMs: 6_000),
                sample(seq: 3, ms: 30_000, firstProofMs: 6_000),
            ]
        )
        nextStats = slowGen2
        rt.gatewayDidArm(31, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 31, instance: instance)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(rt.gatewayNetworkDegraded)

        rt.pauseNetwork(pauseGateway: false)
        XCTAssertFalse(rt.gatewayNetworkDegraded)
        XCTAssertEqual(
            readNetworkEventLabels(paths: paths, accountID: config.id),
            [
                "connected", "gateway_weak_on", "gateway_weak_off_active", "gateway_weak_on", "gateway_weak_off_window",
                "connected", "gateway_weak_on", "gateway_weak_reset",
            ]
        )

        // 9. Reconnect -> degrade -> markNodeReplaced while degraded -> exactly 1 `gateway_weak_reset`.
        let slowGen3 = Gateway.HealthStats(
            generation: 3, nowMonotonicMs: 40_000, lastAdmitMs: 900, totalRounds: 3,
            samples: slowGen2.samples
        )
        nextStats = slowGen3
        rt.gatewayDidArm(32, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 32, instance: instance)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(rt.gatewayNetworkDegraded)

        rt.markNodeReplaced()
        XCTAssertFalse(rt.gatewayNetworkDegraded)
        XCTAssertEqual(
            readNetworkEventLabels(paths: paths, accountID: config.id),
            [
                "connected", "gateway_weak_on", "gateway_weak_off_active", "gateway_weak_on", "gateway_weak_off_window",
                "connected", "gateway_weak_on", "gateway_weak_reset",
                "connected", "gateway_weak_on", "gateway_weak_reset",
            ]
        )

        // 10. Reconnect -> degrade -> stopGatewayHealthPolling (ineligibility) while degraded -> exactly 1 `gateway_weak_reset`.
        let slowGen4 = Gateway.HealthStats(
            generation: 4, nowMonotonicMs: 40_000, lastAdmitMs: 900, totalRounds: 3,
            samples: slowGen2.samples
        )
        nextStats = slowGen4
        rt.netConnected = false
        rt.gatewayDidArm(33, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 33, instance: instance)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(rt.gatewayNetworkDegraded)

        rt.stopGatewayHealthPolling()
        XCTAssertFalse(rt.gatewayNetworkDegraded)
        XCTAssertEqual(
            readNetworkEventLabels(paths: paths, accountID: config.id),
            [
                "connected", "gateway_weak_on", "gateway_weak_off_active", "gateway_weak_on", "gateway_weak_off_window",
                "connected", "gateway_weak_on", "gateway_weak_reset",
                "connected", "gateway_weak_on", "gateway_weak_reset",
                "connected", "gateway_weak_on", "gateway_weak_reset",
            ]
        )

        // 11. Reconnect -> degrade -> teardown while degraded -> exactly 1 `gateway_weak_reset` (no duplicate across stop/clear).
        let slowGen5 = Gateway.HealthStats(
            generation: 5, nowMonotonicMs: 40_000, lastAdmitMs: 900, totalRounds: 3,
            samples: slowGen2.samples
        )
        nextStats = slowGen5
        rt.netConnected = false
        rt.gatewayDidArm(34, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 34, instance: instance)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(rt.gatewayNetworkDegraded)

        rt.teardown(error: nil)
        XCTAssertFalse(rt.gatewayNetworkDegraded)
        XCTAssertEqual(
            readNetworkEventLabels(paths: paths, accountID: config.id),
            [
                "connected", "gateway_weak_on", "gateway_weak_off_active", "gateway_weak_on", "gateway_weak_off_window",
                "connected", "gateway_weak_on", "gateway_weak_reset",
                "connected", "gateway_weak_on", "gateway_weak_reset",
                "connected", "gateway_weak_on", "gateway_weak_reset",
                "connected", "gateway_weak_on", "gateway_weak_reset",
            ]
        )
    }

    @MainActor
    func testSnapshotCacheCountersFreshnessTimebasesAndCleanupBoundaries() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeDirectSocksConfig(latencyMs: 110)
        try store.save(config)
        let rt = AccountRuntime(config: config, store: store)
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "wk-cache-cb")) { _ in }
        defer {
            rt.teardown(error: nil)
            gw.stop()
        }

        var fakeHostNow = ContinuousClock.now
        rt.monotonicNowForTesting = { fakeHostNow }

        var completions: [@Sendable (Result<Gateway.HealthStats, Gateway.Failure>) -> Void] = []
        rt.gatewayHealthPollIntervalForTesting = 60
        rt.fetchGatewayHealthStatsForTesting = { _, done in
            completions.append(done)
        }
        rt.attachGatewayForTesting(gw)
        let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        let instance = try XCTUnwrap(rt.readyVM)

        // Session 1 online -> Poll #1 in flight.
        rt.gatewayDidArm(40, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 40, instance: instance)
        XCTAssertEqual(completions.count, 1)

        // Poll #1 fails before any snapshot accepted: increments pollFailureCount and exposes failure in diagnostics.
        completions[0](.failure(.io))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(rt.gatewayHealthSnapshotCache)
        XCTAssertEqual(rt.gatewayHealthPollFailureCount, 1)
        XCTAssertEqual(rt.gatewayHealthGenerationMismatchCount, 0)
        let diagAfterFail = try XCTUnwrap(rt.gatewayWeakNetworkDiagnostics())
        XCTAssertNil(diagAfterFail.snapshot)
        XCTAssertEqual(diagAfterFail.pollFailureCount, 1)

        // Observe objectWillChange: steady-state poll acceptance (networkDegraded stays false) MUST NOT fire @Published.
        var changeCount = 0
        let cancellable = rt.objectWillChange.sink { _ in changeCount += 1 }
        defer { cancellable.cancel() }

        // Poll #2 succeeds with generation 2 and 2 samples (1 in-window, 1 outside 180s window) + ring-wrapped totalRounds=150.
        rt.pollGatewayHealthStatsOnce()
        XCTAssertEqual(completions.count, 2)
        let statsGen2 = Gateway.HealthStats(
            generation: 2,
            nowMonotonicMs: 300_000,
            lastAdmitMs: 850,
            totalRounds: 150,
            samples: [
                sample(seq: 23, ms: 50_000, trigger: .fastFail, hadWarm: true, startedCold: true, winner: .cold, queueWaitMs: 120, firstProofMs: 1_500),
                sample(seq: 150, ms: 292_500, trigger: .stall, hadWarm: true, startedCold: false, winner: .warm, queueWaitMs: 0, firstProofMs: 420),
            ]
        )
        completions[1](.success(statsGen2))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(changeCount, 0, "non-published snapshot cache update must not trigger SwiftUI objectWillChange")

        // Advance host clock by 3.25s while Rust snapshot remains unchanged:
        // sample.ageMs uses Rust snapshot clock; snapshotAgeMs uses host monotonic clock.
        fakeHostNow = fakeHostNow.advanced(by: .milliseconds(3_250))
        let diagGen2 = try XCTUnwrap(rt.gatewayWeakNetworkDiagnostics())
        let snapGen2 = try XCTUnwrap(diagGen2.snapshot)
        XCTAssertEqual(snapGen2.generation, 2)
        XCTAssertEqual(snapGen2.totalRounds, 150)
        XCTAssertEqual(snapGen2.lastAdmitMs, 850)
        XCTAssertEqual(snapGen2.recoveredAfterSeq, 0)
        XCTAssertEqual(snapGen2.activeSlowColdCount, 0)
        XCTAssertEqual(snapGen2.snapshotAgeMs, 3_250)
        XCTAssertEqual(snapGen2.windowSampleCount, 1)
        XCTAssertEqual(snapGen2.earliestSeq, 23)
        XCTAssertTrue(snapGen2.truncated)
        XCTAssertEqual(snapGen2.samples.count, 2)
        XCTAssertEqual(snapGen2.samples[0].seq, 23)
        XCTAssertEqual(snapGen2.samples[0].ageMs, 250_000)
        XCTAssertEqual(snapGen2.samples[0].trigger, .fastFail)
        XCTAssertEqual(snapGen2.samples[0].winner, .cold)
        XCTAssertEqual(snapGen2.samples[0].queueWaitMs, 120)
        XCTAssertEqual(snapGen2.samples[0].firstProofMs, 1_500)
        XCTAssertEqual(snapGen2.samples[1].seq, 150)
        XCTAssertEqual(snapGen2.samples[1].ageMs, 7_500)
        XCTAssertEqual(snapGen2.samples[1].trigger, .stall)
        XCTAssertEqual(snapGen2.samples[1].winner, .warm)

        // Poll #3: backwards generation (1) -> increments generationMismatchCount, preserves gen 2 cache.
        rt.pollGatewayHealthStatsOnce()
        XCTAssertEqual(completions.count, 3)
        completions[2](.success(Gateway.HealthStats(
            generation: 1, nowMonotonicMs: 310_000, lastAdmitMs: 900, totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 300_000, firstProofMs: 8_000),
                sample(seq: 2, ms: 302_000, firstProofMs: 8_000),
                sample(seq: 3, ms: 305_000, firstProofMs: 8_000),
            ]
        )))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(rt.gatewayHealthGenerationMismatchCount, 1)
        XCTAssertEqual(rt.gatewayHealthSnapshotCache?.generation, 2)
        XCTAssertFalse(rt.gatewayNetworkDegraded)

        // Poll #4: forward-jumped generation (3) -> increments generationMismatchCount, preserves gen 2 cache.
        rt.pollGatewayHealthStatsOnce()
        XCTAssertEqual(completions.count, 4)
        completions[3](.success(Gateway.HealthStats(
            generation: 3, nowMonotonicMs: 320_000, lastAdmitMs: 900, totalRounds: 3, samples: []
        )))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(rt.gatewayHealthGenerationMismatchCount, 2)
        XCTAssertEqual(rt.gatewayHealthSnapshotCache?.generation, 2)

        // Start Poll #5 in Session 1, then pause & reconnect into Session 2 (Poll #6 in flight).
        rt.pollGatewayHealthStatsOnce()
        XCTAssertEqual(completions.count, 5)
        let staleSession1Completion = completions[4]

        // Pause clears old cache & resets counters completely.
        rt.pauseNetwork(pauseGateway: false)
        XCTAssertNil(rt.gatewayHealthSnapshotCache)
        XCTAssertEqual(rt.gatewayHealthPollFailureCount, 0)
        XCTAssertEqual(rt.gatewayHealthGenerationMismatchCount, 0)
        XCTAssertNil(rt.gatewayWeakNetworkDiagnostics())

        // Reconnect starts Session 2 with Poll #6 in flight.
        rt.gatewayDidArm(41, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 41, instance: instance)
        XCTAssertEqual(completions.count, 6)
        let session2Token = try XCTUnwrap(rt.gatewayHealthPollInFlight)

        // Late failure from Session 1's Poll #5 MUST NOT clear Session 2's in-flight token or increment counters.
        staleSession1Completion(.failure(.io))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(rt.gatewayHealthPollInFlight, session2Token)
        XCTAssertEqual(rt.gatewayHealthPollFailureCount, 0)
        XCTAssertEqual(rt.gatewayHealthGenerationMismatchCount, 0)
        XCTAssertNil(rt.gatewayHealthSnapshotCache)

        // Complete Session 2 Poll #6 with 140 samples -> capped at 128, earliestSeq=13, truncated=true.
        let manySamples = (1...140).map { i in
            sample(seq: UInt64(i), ms: UInt64(i) * 1_000, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 250)
        }
        completions[5](.success(Gateway.HealthStats(
            generation: 5, nowMonotonicMs: 141_000, lastAdmitMs: 700, totalRounds: 140, samples: manySamples
        )))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let cappedCache = try XCTUnwrap(rt.gatewayHealthSnapshotCache)
        XCTAssertEqual(cappedCache.samples.count, 128)
        XCTAssertEqual(cappedCache.earliestSeq, 13)
        XCTAssertTrue(cappedCache.truncated)
        XCTAssertEqual(cappedCache.windowSampleCount, 140)

        // markNodeReplaced clears cache & counters.
        rt.markNodeReplaced()
        XCTAssertNil(rt.gatewayHealthSnapshotCache)
        XCTAssertEqual(rt.gatewayHealthPollFailureCount, 0)
        XCTAssertEqual(rt.gatewayHealthGenerationMismatchCount, 0)
        XCTAssertNil(rt.gatewayWeakNetworkDiagnostics())
    }

    @MainActor
    func testDualSourceDiagnosticsExportDismissalDiffAndPrivacyRedaction() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeFixedConfig(latencyMs: 115)
        try store.save(config)
        let rt = AccountRuntime(config: config, store: store)
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "wk-diag-cb")) { _ in }
        defer {
            rt.teardown(error: nil)
            gw.stop()
        }

        var fakeHostNow = ContinuousClock.now
        rt.monotonicNowForTesting = { fakeHostNow }

        var nextStats = Gateway.HealthStats(generation: 4, nowMonotonicMs: 40_000, lastAdmitMs: 920, totalRounds: 0, samples: [])
        rt.gatewayHealthPollIntervalForTesting = 60
        rt.fetchGatewayHealthStatsForTesting = { _, done in
            let snap = nextStats
            done(.success(snap))
        }
        rt.attachGatewayForTesting(gw)
        let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        let instance = try XCTUnwrap(rt.readyVM)
        rt.gatewayDidArm(50, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 50, instance: instance)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // Arm both Xray confirmed-failure latch and Gateway weak-network alert.
        let xrayProc = Process()
        xrayProc.executableURL = URL(fileURLWithPath: "/bin/sh")
        xrayProc.arguments = ["-c", """
        echo "[Error] upstream auth failed: bad password"
        echo "[Error] upstream auth failed: invalid user"
        sleep 10
        """]
        try rt.launchXrayForTesting(xrayProc)
        defer { xrayProc.terminate() }

        let xrayDeadline = Date().addingTimeInterval(3)
        while !rt.xrayNetworkDegraded && Date() < xrayDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(rt.xrayNetworkDegraded)

        let slowSamples = [
            sample(seq: 1, ms: 10_000, trigger: .stall, hadWarm: true, startedCold: true, winner: .cold, queueWaitMs: 100, firstProofMs: 8_200),
            sample(seq: 2, ms: 20_000, trigger: .stall, hadWarm: false, startedCold: true, winner: .cold, queueWaitMs: 0, firstProofMs: 5_800),
            sample(seq: 3, ms: 30_000, trigger: .fastFail, hadWarm: true, startedCold: true, winner: .cold, queueWaitMs: 50, firstProofMs: 6_100),
        ]
        nextStats = Gateway.HealthStats(generation: 4, nowMonotonicMs: 35_000, lastAdmitMs: 920, totalRounds: 3, samples: slowSamples)
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // Gateway recovers independently while Xray remains latched.
        let recoveredSamples = slowSamples + [
            sample(seq: 4, ms: 38_000, trigger: .stall, hadWarm: true, startedCold: false, winner: .warm, queueWaitMs: 0, firstProofMs: 280),
            sample(seq: 5, ms: 42_000, trigger: .stall, hadWarm: true, startedCold: false, winner: .warm, queueWaitMs: 0, firstProofMs: 290),
            sample(seq: 6, ms: 44_000, trigger: .stall, hadWarm: true, startedCold: false, winner: .business, queueWaitMs: 0, firstProofMs: 120),
        ]
        nextStats = Gateway.HealthStats(generation: 4, nowMonotonicMs: 45_000, lastAdmitMs: 920, totalRounds: 6, samples: recoveredSamples)
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // User dismisses degraded banner: sidebar stays amber (.degraded), browser banner hides.
        rt.dismissDegradedNetworkBanner()
        XCTAssertEqual(rt.accountStatus.dot, .degraded, "sidebar must stay amber after banner dismissal while effective degraded is true")
        XCTAssertFalse(BrowserChrome.showsDegradedBanner(
            vmState: rt.vmState, phase: rt.phase, mode: rt.mode, pendingBinding: NodeWizard.needsBinding(rt),
            networkDegraded: rt.networkDegraded, dismissed: rt.isDegradedNetworkBannerDismissed
        ))

        // Inject a forged dynamic line into network.log on disk to verify sanitizer strips it during export.
        let netLogURL = paths.logsDir(config.id).appendingPathComponent("network.log")
        let forgedLine = "2026-12-17T08:10:00Z net: gateway_weak_off(reason=active, slow=3) vless://test-secret@node.example.invalid:443\n"
        let handle = try FileHandle(forWritingTo: netLogURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(forgedLine.utf8))

        // Advance host clock by 2_500ms before exporting.
        fakeHostNow = fakeHostNow.advanced(by: .milliseconds(2_500))
        rt.lastError = "文件夹「/Users/example/PrivateDir」已被替换"

        func collectDiagnostics() throws -> (account: [String: Any], rawJSON: String, netLog: String, outDir: URL) {
            let outDir = root.appendingPathComponent("diag-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            var exporter = DiagnosticsExporter(
                paths: paths,
                accounts: [AppModel.diagnosticsAccountState(for: rt)],
                secretStore: .file,
                appVersion: "0.1.41",
                appBuild: "42"
            )
            exporter.routingTable = { "" }
            try exporter.collect(into: outDir)
            let accountsURL = outDir.appendingPathComponent("accounts.json")
            let netLogOutURL = outDir.appendingPathComponent("logs/account-1-network.log")
            let accountsPerms = (try FileManager.default.attributesOfItem(atPath: accountsURL.path)[.posixPermissions] as? NSNumber)?.intValue
            XCTAssertEqual(accountsPerms, 0o600)
            let netLogPerms = (try FileManager.default.attributesOfItem(atPath: netLogOutURL.path)[.posixPermissions] as? NSNumber)?.intValue
            XCTAssertEqual(netLogPerms, 0o600)
            let data = try Data(contentsOf: accountsURL)
            let raw = String(decoding: data, as: UTF8.self)
            let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            let netLog = try String(contentsOf: netLogOutURL, encoding: .utf8)
            return (try XCTUnwrap(parsed.first), raw, netLog, outDir)
        }

        let exported = try collectDiagnostics()

        // Existing error codes & Xray summary remain intact.
        XCTAssertTrue(exported.account["network_error_code"] is NSNull)
        XCTAssertEqual(exported.account["general_error_code"] as? String, "folder_rejected")
        XCTAssertEqual(exported.account["last_error_code"] as? String, "folder_rejected")
        XCTAssertNotNil(exported.account["xray_recent_failures"] as? [String: Any])

        // Structured gateway_weak_network block reflects independent gateway recovery + Xray latch + dismissal.
        let gwDiag = try XCTUnwrap(exported.account["gateway_weak_network"] as? [String: Any])
        XCTAssertEqual(gwDiag["has_snapshot"] as? Bool, true)
        XCTAssertEqual(gwDiag["generation"] as? Int, 4)
        XCTAssertEqual(gwDiag["total_rounds"] as? Int, 6)
        XCTAssertEqual(gwDiag["last_admit_ms"] as? Int, 920)
        XCTAssertEqual(gwDiag["recovered_after_seq"] as? Int, 6)
        XCTAssertEqual(gwDiag["active_slow_cold_count"] as? Int, 0)
        XCTAssertEqual(gwDiag["gateway_degraded"] as? Bool, false)
        XCTAssertEqual(gwDiag["xray_degraded"] as? Bool, true)
        XCTAssertEqual(gwDiag["effective_degraded"] as? Bool, true)
        XCTAssertEqual(gwDiag["banner_dismissed"] as? Bool, true)
        XCTAssertEqual(gwDiag["snapshot_age_ms"] as? Int, 2_500)
        XCTAssertEqual(gwDiag["poll_failure_count"] as? Int, 0)
        XCTAssertEqual(gwDiag["generation_mismatch_count"] as? Int, 0)
        XCTAssertEqual(gwDiag["window_sample_count"] as? Int, 6)
        XCTAssertEqual(gwDiag["earliest_seq"] as? Int, 1)
        XCTAssertEqual(gwDiag["truncated"] as? Bool, false)
        XCTAssertTrue(gwDiag["next_window_expiry_ms"] is NSNull)

        let exportedSamples = try XCTUnwrap(gwDiag["samples"] as? [[String: Any]])
        XCTAssertEqual(exportedSamples.count, 6)
        XCTAssertEqual(exportedSamples[0]["seq"] as? Int, 1)
        XCTAssertEqual(exportedSamples[0]["age_ms"] as? Int, 35_000)
        XCTAssertEqual(exportedSamples[0]["trigger"] as? String, "stall")
        XCTAssertEqual(exportedSamples[0]["had_warm"] as? Bool, true)
        XCTAssertEqual(exportedSamples[0]["started_cold"] as? Bool, true)
        XCTAssertEqual(exportedSamples[0]["winner"] as? String, "cold")
        XCTAssertEqual(exportedSamples[0]["first_proof_ms"] as? Int, 8_200)
        XCTAssertEqual(exportedSamples[0]["queue_wait_ms"] as? Int, 100)
        XCTAssertEqual(exportedSamples[2]["trigger"] as? String, "fast_fail")
        XCTAssertEqual(exportedSamples[4]["winner"] as? String, "warm")
        XCTAssertEqual(exportedSamples[4]["age_ms"] as? Int, 3_000)
        XCTAssertEqual(exportedSamples[5]["winner"] as? String, "business")
        XCTAssertEqual(exportedSamples[5]["age_ms"] as? Int, 1_000)

        // Exported network.log keeps fixed enum events and drops the forged dynamic line.
        XCTAssertTrue(exported.netLog.contains("net: connected"))
        XCTAssertTrue(exported.netLog.contains("net: gateway_weak_on"))
        XCTAssertTrue(exported.netLog.contains("net: gateway_weak_off_active"))
        XCTAssertFalse(exported.netLog.contains("reason=active"))
        XCTAssertFalse(exported.netLog.contains("test-secret"))
        XCTAssertFalse(exported.netLog.contains("node.example.invalid"))
        XCTAssertTrue(exported.netLog.contains("已省略 1 行"))

        // Zero sensitive fields leaked in accounts.json.
        for forbidden in ["192.0.2.10", "198.51.100.42", "PrivateDir", "/Users/example", "test-secret", "node.example.invalid"] {
            XCTAssertFalse(exported.rawJSON.contains(forbidden), "accounts.json leaked \(forbidden)")
        }

        // After teardown, stale gateway_weak_network cache MUST NOT be exported.
        rt.teardown(error: nil)
        let afterStop = try collectDiagnostics()
        XCTAssertNil(afterStop.account["gateway_weak_network"], "stale gateway snapshot must not be exported after teardown")

        // Diagnostics export with poll failures before any accepted snapshot exports has_snapshot=false cleanly.
        let failOnlyState = DiagnosticsExporter.AccountState(
            config: config, vmState: "running", netConnected: true, lastError: nil,
            claudeLoggedIn: nil, claudePlan: nil, recentXrayFailures: nil,
            gatewayWeakNetwork: GatewayWeakNetworkDiagnostics(
                gatewayDegraded: false, xrayDegraded: true, effectiveDegraded: true,
                bannerDismissed: false, pollFailureCount: 3, generationMismatchCount: 0, snapshot: nil
            )
        )
        let failOnlyOut = root.appendingPathComponent("diag-fail-only", isDirectory: true)
        try FileManager.default.createDirectory(at: failOnlyOut, withIntermediateDirectories: true)
        var failExporter = DiagnosticsExporter(
            paths: paths, accounts: [failOnlyState], secretStore: .file, appVersion: "0.1.41", appBuild: "42"
        )
        failExporter.routingTable = { "" }
        try failExporter.collect(into: failOnlyOut)
        let failData = try Data(contentsOf: failOnlyOut.appendingPathComponent("accounts.json"))
        let failParsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: failData) as? [[String: Any]])
        let failGW = try XCTUnwrap(failParsed.first?["gateway_weak_network"] as? [String: Any])
        XCTAssertEqual(failGW["has_snapshot"] as? Bool, false)
        XCTAssertTrue(failGW["generation"] is NSNull)
        XCTAssertTrue(failGW["snapshot_age_ms"] is NSNull)
        XCTAssertEqual(failGW["poll_failure_count"] as? Int, 3)
        XCTAssertEqual(failGW["xray_degraded"] as? Bool, true)
        XCTAssertEqual(failGW["effective_degraded"] as? Bool, true)
        XCTAssertEqual((failGW["samples"] as? [[String: Any]])?.count, 0)

        // Non-fixed-node account MUST NOT export gateway_weak_network.
        let offlineID = AccountID("off01")!
        let offlineConfig = AccountConfig(
            id: offlineID, displayName: "离线环境", macAddress: "02:11:22:33:44:77",
            cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA"
        )
        try store.save(offlineConfig)
        let offlineRT = AccountRuntime(config: offlineConfig, store: store)
        defer { offlineRT.teardown(error: nil) }
        XCTAssertNil(AppModel.diagnosticsAccountState(for: offlineRT).gatewayWeakNetwork)
    }

    @MainActor
    func testDiagnosticsSnapshotRejectsStaleCacheDuringOffMainRevocationWindow() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeDirectSocksConfig(latencyMs: 110)
        try store.save(config)
        let rt = AccountRuntime(config: config, store: store)
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "wk-rev-win-cb")) { _ in }
        defer {
            rt.teardown(error: nil)
            gw.stop()
        }

        let stats = Gateway.HealthStats(
            generation: 7, nowMonotonicMs: 25_000, lastAdmitMs: 800, totalRounds: 1,
            samples: [
                sample(seq: 1, ms: 20_000, trigger: .stall, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 320),
            ]
        )
        rt.gatewayHealthPollIntervalForTesting = 60
        rt.fetchGatewayHealthStatsForTesting = { _, done in done(.success(stats)) }
        rt.attachGatewayForTesting(gw)
        let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        let instance = try XCTUnwrap(rt.readyVM)
        rt.gatewayDidArm(60, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 60, instance: instance)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // Live online session exposes accepted snapshot.
        XCTAssertEqual(rt.gatewayWeakNetworkDiagnostics()?.snapshot?.generation, 7)

        // Case 1: Pending host path outage set before pause/clear finishes -> no stale cache exported.
        rt.pendingHostPath = NetworkChangeFilter.Signature(satisfied: false, interfaces: [])
        XCTAssertNil(rt.gatewayWeakNetworkDiagnostics())
        XCTAssertNil(AppModel.diagnosticsAccountState(for: rt).gatewayWeakNetwork)
        rt.pendingHostPath = nil
        XCTAssertEqual(rt.gatewayWeakNetworkDiagnostics()?.snapshot?.generation, 7)

        // Case 2: Off-main Rust forwarding revocation before main actor settles -> no stale cache exported.
        rt.netGate.revokeForwarding(ifCurrent: rt.netGeneration)
        XCTAssertNotNil(rt.gatewayHealthSnapshotCache, "main actor cleanup has not run yet")
        XCTAssertNil(rt.gatewayWeakNetworkDiagnostics(), "forwarding revocation must immediately hide stale cache")
        XCTAssertNil(AppModel.diagnosticsAccountState(for: rt).gatewayWeakNetwork)

        // Re-arm and re-accept snapshot for Case 3.
        let gen2 = rt.netGate.advance()
        rt.gatewayDidArm(61, generation: gen2, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 61, instance: instance)
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(rt.gatewayWeakNetworkDiagnostics()?.snapshot?.generation, 7)

        // Case 3: Off-main netGate.advance() (generation bump) before main actor settles -> no stale cache exported.
        _ = rt.netGate.advance()
        XCTAssertNotNil(rt.gatewayHealthSnapshotCache)
        XCTAssertNil(rt.gatewayWeakNetworkDiagnostics(), "off-main netGate generation advance must hide stale cache")

        // Re-arm and re-accept snapshot for Case 4.
        let gen3 = rt.netGeneration
        rt.gatewayDidArm(62, generation: gen3, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 62, instance: instance)
        rt.pollGatewayHealthStatsOnce()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(rt.gatewayWeakNetworkDiagnostics()?.snapshot?.generation, 7)

        // Case 4: Off-main netGate.close() before main actor cleanup -> no stale cache exported.
        rt.netGate.close()
        XCTAssertNotNil(rt.gatewayHealthSnapshotCache)
        XCTAssertNil(rt.gatewayWeakNetworkDiagnostics(), "closed netGate must immediately hide stale cache")
        XCTAssertNil(AppModel.diagnosticsAccountState(for: rt).gatewayWeakNetwork)
    }

    @MainActor
    func testExportDiagnosticsCapturesLiveAccountStateAfterSavePanelConfirmation() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let config = makeDirectSocksConfig(latencyMs: 110)
        try store.save(config)

        let model = try AppModel(paths: paths, secrets: nil)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "wk-panel-cb")) { _ in }
        defer {
            rt.teardown(error: nil)
            gw.stop()
        }

        var fakeHostNow = ContinuousClock.now
        rt.monotonicNowForTesting = { fakeHostNow }

        var nextStats = Gateway.HealthStats(
            generation: 1, nowMonotonicMs: 35_000, lastAdmitMs: 900, totalRounds: 3,
            samples: [
                sample(seq: 1, ms: 10_000, firstProofMs: 6_000),
                sample(seq: 2, ms: 20_000, firstProofMs: 6_000),
                sample(seq: 3, ms: 30_000, firstProofMs: 6_000),
            ]
        )
        rt.gatewayHealthPollIntervalForTesting = 60
        rt.fetchGatewayHealthStatsForTesting = { _, done in
            let snap = nextStats
            done(.success(snap))
        }
        rt.attachGatewayForTesting(gw)
        let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        let instance = try XCTUnwrap(rt.readyVM)
        rt.gatewayDidArm(70, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 70, instance: instance)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(rt.gatewayNetworkDegraded)

        // Sub-check A: Cancelling the save panel never invokes collectAccounts.
        var cancelCollectCalls = 0
        var pendingCancelConfirm: (@MainActor (NSApplication.ModalResponse, URL?) -> Void)?
        model.maintenance.presentDiagnosticsSavePanelForTesting = { _, _, confirm in
            pendingCancelConfirm = confirm
        }
        model.maintenance.exportDiagnostics(
            collectAccounts: {
                cancelCollectCalls += 1
                return []
            },
            secretStore: .file,
            window: nil
        )
        XCTAssertEqual(cancelCollectCalls, 0, "collectAccounts must not run before save panel confirmation")
        pendingCancelConfirm?(.cancel, nil)
        XCTAssertEqual(cancelCollectCalls, 0, "cancelled save panel must never invoke collectAccounts")

        // Sub-check B: While save panel is open via AppModel.exportDiagnostics(), network disconnects & reconnects
        // to generation 2; confirming the panel MUST export generation 2 (not stale pre-panel generation 1).
        var pendingConfirm: (@MainActor (NSApplication.ModalResponse, URL?) -> Void)?
        model.maintenance.presentDiagnosticsSavePanelForTesting = { _, _, confirm in
            pendingConfirm = confirm
        }

        let exportDone = expectation(description: "diagnostics zip exported")
        var exportResult: Result<URL, Error>?
        model.maintenance.onDiagnosticsExportFinishedForTesting = { res in
            exportResult = res
            exportDone.fulfill()
        }

        model.exportDiagnostics()
        XCTAssertNotNil(pendingConfirm, "save panel hook must have been presented")
        XCTAssertFalse(model.maintenance.exporting)

        // Mutate state while user is sitting in the save panel: pause -> reconnect to gen 2 -> advance clock 1.5s.
        rt.pauseNetwork(pauseGateway: false)
        nextStats = Gateway.HealthStats(
            generation: 2, nowMonotonicMs: 12_000, lastAdmitMs: 650, totalRounds: 1,
            samples: [
                sample(seq: 1, ms: 9_000, trigger: .stall, hadWarm: true, startedCold: false, winner: .warm, firstProofMs: 260),
            ]
        )
        rt.gatewayDidArm(71, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 71, instance: instance)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        fakeHostNow = fakeHostNow.advanced(by: .milliseconds(1_500))

        let zipURL = root.appendingPathComponent("deferred-diag.zip")
        pendingConfirm?(.OK, zipURL)
        wait(for: [exportDone], timeout: 10)
        _ = try XCTUnwrap(exportResult).get()

        // Extract accounts.json from exported zip and verify post-confirmation gen 2 snapshot & fresh age.
        let extractDir = root.appendingPathComponent("extracted-diag", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zipURL.path, extractDir.path]
        try unzip.run()
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)

        let accountsData = try Data(contentsOf: extractDir.appendingPathComponent("cchouse-diagnostics/accounts.json"))
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: accountsData) as? [[String: Any]])
        let first = try XCTUnwrap(parsed.first)
        let gwDiag = try XCTUnwrap(first["gateway_weak_network"] as? [String: Any])
        XCTAssertEqual(gwDiag["generation"] as? Int, 2, "must export post-confirmation generation, not stale pre-panel gen 1")
        XCTAssertEqual(gwDiag["last_admit_ms"] as? Int, 650)
        XCTAssertEqual(gwDiag["gateway_degraded"] as? Bool, false)
        XCTAssertEqual(gwDiag["snapshot_age_ms"] as? Int, 1_500)

        // Sub-check C: If network disconnects/pauses while save panel is open, confirming exports NO stale gateway block.
        let exportDone2 = expectation(description: "diagnostics zip exported after disconnect")
        var exportResult2: Result<URL, Error>?
        model.maintenance.onDiagnosticsExportFinishedForTesting = { res in
            exportResult2 = res
            exportDone2.fulfill()
        }
        pendingConfirm = nil
        model.exportDiagnostics()
        XCTAssertNotNil(pendingConfirm)

        rt.pauseNetwork(pauseGateway: false)
        let zipURL2 = root.appendingPathComponent("deferred-diag-paused.zip")
        pendingConfirm?(.OK, zipURL2)
        wait(for: [exportDone2], timeout: 10)
        _ = try XCTUnwrap(exportResult2).get()

        let extractDir2 = root.appendingPathComponent("extracted-diag-paused", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir2, withIntermediateDirectories: true)
        let unzip2 = Process()
        unzip2.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip2.arguments = ["-x", "-k", zipURL2.path, extractDir2.path]
        try unzip2.run()
        unzip2.waitUntilExit()
        XCTAssertEqual(unzip2.terminationStatus, 0)

        let accountsData2 = try Data(contentsOf: extractDir2.appendingPathComponent("cchouse-diagnostics/accounts.json"))
        let parsed2 = try XCTUnwrap(try JSONSerialization.jsonObject(with: accountsData2) as? [[String: Any]])
        let first2 = try XCTUnwrap(parsed2.first)
        XCTAssertEqual(first2["net_connected"] as? Bool, false)
        XCTAssertNil(first2["gateway_weak_network"], "disconnecting while save panel is open must not export stale gateway cache")
    }
}

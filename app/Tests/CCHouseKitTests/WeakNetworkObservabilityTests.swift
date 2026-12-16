import AppKit
import CCHCore
import CCHGateway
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
}

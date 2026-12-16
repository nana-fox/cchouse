import AppKit
import CCHCore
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
}

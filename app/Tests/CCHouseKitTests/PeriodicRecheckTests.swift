import CCHCore
import Foundation
import XCTest
@testable import CCHouseKit

final class PeriodicRecheckTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cch-recheck-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    func testPeriodicTransientFailureDoesNotDisconnect() {
        let decision = RecheckPolicy.decide(
            trigger: .periodic,
            expectedIP: "203.0.113.10",
            outcome: .failure(ProxyProbe.ProbeError.timeout)
        )
        XCTAssertEqual(decision, .ignoreTransientFailure)
    }

    func testPeriodicDeterministicTLSHandshakeTriggersReconnect() {
        let err = ProxyProbe.ProbeError.nethelper(
            NetHelperFailure(code: "tls_handshake_failed", message: "TLS 握手失败", kind: .tlsHandshake)
        )
        let decision = RecheckPolicy.decide(
            trigger: .periodic,
            expectedIP: "203.0.113.10",
            outcome: .failure(err)
        )
        XCTAssertEqual(decision, .reconnect(reason: "\(err)"))
    }

    func testPeriodicNonDeterministicNetHelperFailuresRemainIgnored() {
        for kind in [NetHelperFailure.Kind.upstreamConnect, .dnsProbe, .exitLookup, .unknown] {
            let err = ProxyProbe.ProbeError.nethelper(
                NetHelperFailure(code: nil, message: "transient", kind: kind)
            )
            let decision = RecheckPolicy.decide(
                trigger: .periodic,
                expectedIP: "203.0.113.10",
                outcome: .failure(err)
            )
            XCTAssertEqual(decision, .ignoreTransientFailure, "expected \(kind) to remain ignored on periodic recheck")
        }
    }

    func testManualTransientFailureStillReconnects() {
        let decision = RecheckPolicy.decide(
            trigger: .manual,
            expectedIP: "203.0.113.10",
            outcome: .failure(ProxyProbe.ProbeError.timeout)
        )
        XCTAssertEqual(decision, .reconnect(reason: "\(ProxyProbe.ProbeError.timeout)"))
    }

    func testWakeFailureTriggersReconnectAndDriftRequiresConfirmation() {
        let timeoutDecision = RecheckPolicy.decide(
            trigger: .wake,
            expectedIP: "203.0.113.10",
            outcome: .failure(ProxyProbe.ProbeError.timeout)
        )
        XCTAssertEqual(timeoutDecision, .reconnect(reason: "\(ProxyProbe.ProbeError.timeout)"))

        let deadProxy = ProxyProbe.ProbeError.nethelper(
            NetHelperFailure(code: "upstream_connect_failed", message: "上游断开", kind: .upstreamConnect)
        )
        XCTAssertEqual(
            RecheckPolicy.decide(trigger: .wake, expectedIP: "203.0.113.10", outcome: .failure(deadProxy)),
            .reconnect(reason: "\(deadProxy)")
        )

        let drifted = ProxyProbe.Result(ip: "198.51.100.77", location: "Osaka, JP", isp: "ExampleISP", latencyMs: 90)
        XCTAssertEqual(
            RecheckPolicy.decide(trigger: .wake, expectedIP: "203.0.113.10", outcome: .success(drifted)),
            .confirmExitChange(expected: "203.0.113.10", observed: "198.51.100.77")
        )

        let same = ProxyProbe.Result(ip: "203.0.113.10", location: "Tokyo, JP", isp: "ExampleISP", latencyMs: 45)
        XCTAssertEqual(
            RecheckPolicy.decide(trigger: .wake, expectedIP: "203.0.113.10", outcome: .success(same)),
            .record(same)
        )
    }

    func testNeedsUserActionAlwaysHoldsAndPauses() {
        for trigger in [RecheckTrigger.periodic, .manual] {
            let err = ProxyProbe.ProbeError.notIPv4
            XCTAssertTrue(err.needsUserAction)
            let decision = RecheckPolicy.decide(
                trigger: trigger,
                expectedIP: "203.0.113.10",
                outcome: .failure(err)
            )
            XCTAssertEqual(decision, .holdForUser(reason: "\(err)"))
        }
    }

    func testExitIPDriftAlwaysRequiresConfirmation() {
        let drifted = ProxyProbe.Result(ip: "198.51.100.42", location: "Tokyo, JP", isp: "ExampleISP", latencyMs: 120)
        for trigger in [RecheckTrigger.periodic, .manual] {
            let decision = RecheckPolicy.decide(
                trigger: trigger,
                expectedIP: "203.0.113.10",
                outcome: .success(drifted)
            )
            XCTAssertEqual(decision, .confirmExitChange(expected: "203.0.113.10", observed: "198.51.100.42"))
        }
    }

    func testMatchingExitIPRecordsProbe() {
        let ok = ProxyProbe.Result(ip: "203.0.113.10", location: "Boston, US", isp: "ExampleISP", latencyMs: 420)
        for trigger in [RecheckTrigger.periodic, .manual] {
            let decision = RecheckPolicy.decide(
                trigger: trigger,
                expectedIP: "203.0.113.10",
                outcome: .success(ok)
            )
            XCTAssertEqual(decision, .record(ok))
        }
    }

    func testPeriodicIntervalIsFifteenMinutes() {
        XCTAssertEqual(AccountRuntime.periodicRecheckInterval, 900)
    }

    @MainActor
    func testRecordProbeSkipsDiskWriteWhenMetadataUnchanged() throws {
        let home = dir.appendingPathComponent("home")
        let paths = CCHPaths(root: home)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let id = AccountID("acc")!
        let initialProbe = AccountConfig.Probe(
            ip: "203.0.113.10", location: "Boston, US", isp: "ExampleISP",
            latencyMs: 500, checkedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let rawConfig = AccountConfig(
            id: id, displayName: "acc", macAddress: "02:00:00:00:00:01",
            cpus: 2, memoryMiB: 2048, network: .fixedNode,
            proxy: .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080", keychainRef: AccountConfig.keychainRef(for: id)),
            lastProbe: initialProbe, createdAt: Date(), machineIdB64: "AAAA"
        )
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        let config = try store.save(rawConfig)
        let rt = AccountRuntime(config: config, store: store)
        defer { rt.teardown(error: nil) }
        let beforeGen = try store.load(config.id).generation
        // Same IP/location/ISP with new latency: updates displayedProbe in memory while keeping config == disk.
        rt.recordProbe(.init(ip: "203.0.113.10", location: "Boston, US", isp: "ExampleISP", latencyMs: 1234))
        XCTAssertEqual(rt.displayedProbe?.latencyMs, 1234)
        XCTAssertEqual(try store.load(config.id).generation, beforeGen)
        XCTAssertEqual(rt.config, try store.load(config.id), "config must stay equal to disk for bindingRetry")

        // Changed location/ISP: persists to disk and bumps generation.
        rt.recordProbe(.init(ip: "203.0.113.10", location: "New York, US", isp: "ExampleISP", latencyMs: 800))
        let after = try store.load(config.id)
        XCTAssertEqual(after.generation, beforeGen + 1)
        XCTAssertEqual(after.lastProbe?.location, "New York, US")
        XCTAssertEqual(rt.displayedProbe?.location, "New York, US")
        XCTAssertEqual(rt.config, after)
    }

    func testNetworkEventLogAppendsAcrossInstancesAndCapsSize() throws {
        let url = dir.appendingPathComponent("network.log")
        let log1 = NetworkEventLog(url: url, maxBytes: 512)
        log1.record(.connected)
        log1.record(.periodicRecheckFailed)

        // A fresh instance appends without wiping history.
        let log2 = NetworkEventLog(url: url, maxBytes: 512)
        log2.record(.gatewayPaused)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("net: connected"))
        XCTAssertTrue(text.contains("net: periodic_recheck_failed"))
        XCTAssertTrue(text.contains("net: gateway_paused"))

        // Permissions are 0600.
        let perms = (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        // Bounded growth: many writes stay within cap, keep latest events, and preserve 0600 permissions.
        for _ in 0..<40 { log2.record(.periodicRecheckFailed) }
        log2.record(.manualRetry)
        let capped = try Data(contentsOf: url)
        XCTAssertLessThanOrEqual(capped.count, 512)
        XCTAssertTrue(String(decoding: capped, as: UTF8.self).contains("net: manual_retry"))
        let postTruncPerms = (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(postTruncPerms, 0o600)
    }

    func testNetworkEventLogRejectsSymlinksForWriteAndRead() throws {
        let target = dir.appendingPathComponent("victim.txt")
        try Data("untouched\n".utf8).write(to: target)
        let link = dir.appendingPathComponent("network.log")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let log = NetworkEventLog(url: link, maxBytes: 512)
        log.record(.connected)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "untouched\n")
        XCTAssertNil(NetworkEventLog.readSanitized(at: link))
    }

    func testNetworkEventLogSanitizerDropsInjectedLines() {
        let raw = """
        2026-12-11T07:42:50Z net: gateway_paused
        2026-12-11T07:42:51Z net: secret_leak_vless://user@host:443
        not-a-timestamp net: connected
        2026-12-11T07:42:52Z net: connected
        """
        let clean = NetworkEventLog.sanitizedLog(raw)
        XCTAssertTrue(clean.contains("2026-12-11T07:42:50Z net: gateway_paused"))
        XCTAssertTrue(clean.contains("2026-12-11T07:42:52Z net: connected"))
        XCTAssertFalse(clean.contains("secret_leak"))
        XCTAssertFalse(clean.contains("not-a-timestamp"))
        XCTAssertTrue(clean.contains("已省略 2 行"))
    }
}

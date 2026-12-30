import CCHCore
import CCHGateway
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

@MainActor
final class SocksAuthRuntimePolicyTests: XCTestCase {
    private var roots: [URL] = []

    nonisolated private static let realAccountRejectedLine =
        "2026/12/17 11:08:57.908639 [Info] [3442359946] app/proxyman/outbound: app/proxyman/outbound: failed to process outbound traffic > proxy/socks: failed to establish connection to server > proxy/socks: server rejects account: 1\n"
    nonisolated private static let realConnectRejectedLine =
        "2026/12/17 11:08:58.341612 [Info] [3643300733] app/proxyman/outbound: app/proxyman/outbound: failed to process outbound traffic > proxy/socks: failed to establish connection to server > proxy/socks: server rejects request: 2\n"
    nonisolated private static let realAuthMethodUnsupportedLine =
        "2026/12/17 11:08:58.793046 [Info] [1846953860] app/proxyman/outbound: app/proxyman/outbound: failed to process outbound traffic > proxy/socks: failed to establish connection to server > proxy/socks: auth method not supported.\n"
    nonisolated private static let broadAuthLine =
        "[Error] upstream auth failed: bad password\n"

    override func tearDown() {
        for r in roots { try? FileManager.default.removeItem(at: r) }
        roots.removeAll()
        super.tearDown()
    }

    private func makeRoot(_ prefix: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        roots.append(dir)
        return dir
    }

    private func writeHelper(in root: URL, script: String) throws -> URL {
        let url = root.appendingPathComponent("nethelper-\(UUID().uuidString.prefix(6)).sh")
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makeSequenceHelper(in root: URL, responses: [String]) throws -> URL {
        let counter = root.appendingPathComponent("helper-count-\(UUID().uuidString.prefix(6))")
        let cases = responses.enumerated().map { idx, resp -> String in
            let n = idx + 1
            if resp == "ok" {
                return """
                \(n))
                  printf '%s' '{"ip":"203.0.113.42","location":"Tokyo","isp":"ExampleISP","latency_ms":18}'
                  exit 0
                  ;;
                """
            }
            return """
            \(n))
              printf '%s' '{"error_code":"\(resp)","message":"helper \(resp)"}' >&2
              exit 1
              ;;
            """
        }.joined(separator: "\n")
        let script = """
        #!/bin/sh
        cat >/dev/null
        c=0
        if [ -f '\(counter.path)' ]; then c=$(cat '\(counter.path)'); fi
        c=$((c + 1))
        printf '%s' "$c" > '\(counter.path)'
        case "$c" in
        \(cases)
        *)
          printf '%s' '{"error_code":"upstream_connect_failed","message":"fallback fail"}' >&2
          exit 1
          ;;
        esac
        """
        return try writeHelper(in: root, script: script)
    }

    private func makeRuntime(
        root: URL,
        secret: ProxySecret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080"),
        baselineIP: String? = "203.0.113.42",
        drainDelay: TimeInterval = 0.01,
        backoffDelay: TimeInterval = 0.05
    ) throws -> (AccountRuntime, AccountStore, Gateway, UUID) {
        try DataLayout.prepare(root)
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let id = AccountID("socks-auth-test")!
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        var config = AccountConfig(
            id: id, displayName: "SOCKS 测试", macAddress: "02:aa:bb:cc:dd:ee",
            cpus: 2, memoryMiB: 2048, network: .fixedNode, proxy: nil,
            createdAt: Date(), machineIdB64: "AAAA"
        )
        config.proxy = AccountStore.proxyBlock(
            id: id, node: try NodeURI.parseStored(secret.exit).get(), secret: secret
        )
        if let baselineIP {
            config.lastProbe = AccountConfig.Probe(
                ip: baselineIP, location: "Tokyo", isp: "ExampleISP", latencyMs: 12, checkedAt: Date()
            )
        }
        try store.secrets.save(secret, for: id)
        try store.save(config)

        let rt = AccountRuntime(config: config, store: store, netGate: NetGate())
        let instance = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        let gw = try rt.makeGateway(for: instance)
        rt.attachGatewayForTesting(gw)
        rt.xrayDiagnosticsDrainDelayForTesting = drainDelay
        rt.reconnectBackoffDelayForTesting = backoffDelay
        return (rt, store, gw, instance)
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        @discardableResult
        func increment() -> Int { lock.withLock { value += 1; return value } }
    }

    private final class AtomicBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ initial: T) { value = initial }
        var current: T {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    // MARK: - 1. Six lines on same child = 1st strike (retrying); 2nd distinct child = holdForUser + no 3rd retry + sleep/wake respects hold

    func testSingleChildSixLinesCountsOnceThenSecondDistinctChildHoldsAndBlocksAutoRetry() throws {
        let root = makeRoot("cch-529-two-strike")
        let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
        let (rt, _, _, instance) = try makeRuntime(root: root, secret: secret, backoffDelay: 0.25)
        defer { rt.teardown(error: nil) }

        rt.probeHelperOverrideForTesting = try makeSequenceHelper(
            in: root,
            responses: ["upstream_connect_failed", "upstream_connect_failed", "upstream_connect_failed"]
        )
        // Seed stale pending exit approvals to verify 1st rejection clears them.
        rt.pendingAcceptedIP = .init(
            vmID: instance,
            nodeBindingGeneration: rt.nodeReplacementGeneration,
            hostPathEpoch: rt.hostRevocation.currentHostEpoch,
            exactIP: "198.51.100.77"
        )
        rt.pendingExitConfirmation = .init(
            vmID: instance,
            nodeBindingGeneration: rt.nodeReplacementGeneration,
            observedIP: "198.51.100.77"
        )

        let launches = AtomicCounter()
        rt.startUpstreamSessionForTesting = { _, _ in
            let n = launches.increment()
            let log = try XrayDiagnosticLog(url: root.appendingPathComponent("xray-\(n).log"))
            // 6 concurrent request rejections inside a single probe must still count as 1 strike.
            for _ in 0..<6 {
                log.feed(Data(Self.realAccountRejectedLine.utf8))
            }
            return XraySupervisor.LaunchSession(
                endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: UInt16(18000 + n)),
                diagnostics: log,
                isCurrent: { true }
            )
        }

        rt.connectNetwork(secret: secret, userInitiated: false)

        // Wait for 1st strike to settle BEFORE 2nd launch fires (backoffDelay = 0.25s).
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            rt.lastSocksAuthRejection != nil && rt.networkError == AccountRuntime.socksAuthRejectedRetryingFailure
        })
        XCTAssertEqual(launches.count, 1)
        XCTAssertFalse(rt.holdForUser, "1st rejection must continue backoff retry, not hold")
        XCTAssertTrue(rt.reconnecting)
        XCTAssertNil(rt.pendingAcceptedIP, "1st rejection must clear stale pending accepted IP")
        XCTAssertNil(rt.pendingExitConfirmation, "1st rejection must clear stale exit confirmation")

        // Let the single backoff retry run a 2nd distinct Xray child -> must escalate to holdForUser.
        XCTAssertTrue(waitUntil(timeout: 2.0) { rt.holdForUser })
        XCTAssertEqual(launches.count, 2)
        XCTAssertFalse(rt.reconnecting)
        XCTAssertEqual(rt.networkError, AccountRuntime.socksAuthRejectedHoldFailure)
        XCTAssertNil(rt.lastSocksAuthRejection)

        // Wait well past backoff delay: NO 3rd automatic attempt may ever start.
        RunLoop.main.run(until: Date().addingTimeInterval(0.45))
        XCTAssertEqual(launches.count, 2, "must not launch a 3rd child after holdForUser")
        XCTAssertTrue(rt.holdForUser)

        // Sleep + host recovery while already holdForUser must NOT auto-reconnect or wipe networkError.
        let offline = NetworkChangeFilter.Signature(satisfied: false, interfaces: [])
        let wifi = NetworkChangeFilter.Signature(satisfied: true, interfaces: ["en0"])
        rt.hostNetworkInvalidated(offline, reason: .sleep)
        rt.hostNetworkRestored(wifi)
        rt.hostNetworkRecovered(hostEpoch: rt.hostRevocation.currentHostEpoch)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(launches.count, 2, "sleep/wake must not auto-reconnect when holdForUser is set")
        XCTAssertTrue(rt.holdForUser)
        XCTAssertEqual(rt.networkError, AccountRuntime.socksAuthRejectedHoldFailure)

        // Unauthorized manual retry while Mac is offline must NOT clear holdForUser.
        rt.hostNetworkInvalidated(offline, reason: .network)
        rt.reconnectNow(userInitiated: true)
        XCTAssertTrue(rt.holdForUser, "unauthorized offline retry click must not clear holdForUser")
        XCTAssertEqual(launches.count, 2)
    }

    // MARK: - 2. Same childSessionID repeating must NOT escalate to 2nd strike

    func testSameChildSessionIDNeverCountsAsTwoStrikes() throws {
        let root = makeRoot("cch-529-same-session")
        let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
        let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, backoffDelay: 5.0)
        defer { rt.teardown(error: nil) }

        rt.probeHelperOverrideForTesting = try makeSequenceHelper(
            in: root,
            responses: ["dns_probe_failed", "dns_probe_failed"]
        )
        let sharedLog = try XrayDiagnosticLog(url: root.appendingPathComponent("shared.log"))
        sharedLog.feed(Data(Self.realAccountRejectedLine.utf8))

        let launches = AtomicCounter()
        rt.startUpstreamSessionForTesting = { _, _ in
            _ = launches.increment()
            return XraySupervisor.LaunchSession(
                endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: 18100),
                diagnostics: sharedLog,
                isCurrent: { true }
            )
        }

        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil { rt.lastSocksAuthRejection?.childSessionID == sharedLog.sessionID })
        XCTAssertFalse(rt.holdForUser)
        // Old DNS text must be completely replaced.
        XCTAssertEqual(rt.networkError, AccountRuntime.socksAuthRejectedRetryingFailure)
        XCTAssertFalse((rt.networkError ?? "").contains("DNS"))

        // Second connect reusing the exact same childSessionID must NOT hold.
        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil { launches.count == 2 && rt.reconnecting && rt.retryCount >= 2 })
        XCTAssertFalse(rt.holdForUser, "identical childSessionID must not count as a second distinct child")
    }

    // MARK: - 3. Auth method unsupported (05 ff), CONNECT REP 02, broad auth, native terminals

    func testAuthMethodUnsupportedHoldsImmediatelyWithoutCountingPasswordRejection() throws {
        let root = makeRoot("cch-529-method-ff")
        let secret = ProxySecret(exit: "socks://u:p@192.0.2.10:1080") // alias scheme
        let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, backoffDelay: 5.0)
        defer { rt.teardown(error: nil) }

        rt.probeHelperOverrideForTesting = try makeSequenceHelper(in: root, responses: ["upstream_connect_failed"])
        rt.startUpstreamSessionForTesting = { _, _ in
            let log = try XrayDiagnosticLog(url: root.appendingPathComponent("ff.log"))
            log.feed(Data(Self.realAuthMethodUnsupportedLine.utf8))
            return XraySupervisor.LaunchSession(
                endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: 18200),
                diagnostics: log,
                isCurrent: { true }
            )
        }

        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil { rt.holdForUser })
        XCTAssertFalse(rt.reconnecting)
        XCTAssertNil(rt.lastSocksAuthRejection)
        XCTAssertTrue((rt.networkError ?? "").contains("代理不支持当前认证方式"), "got: \(rt.networkError ?? "nil")")
    }

    func testConnectRejectedAndBroadAuthNeverHold() throws {
        let root = makeRoot("cch-529-non-auth")
        let secret = ProxySecret(exit: "socks5h://u:p@proxy.example.com:1080") // alias + domain
        let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, backoffDelay: 0.05)
        defer { rt.teardown(error: nil) }

        rt.probeHelperOverrideForTesting = try makeSequenceHelper(
            in: root,
            responses: ["upstream_connect_failed", "upstream_connect_failed", "upstream_connect_failed"]
        )
        let launches = AtomicCounter()
        rt.startUpstreamSessionForTesting = { _, _ in
            let n = launches.increment()
            let log = try XrayDiagnosticLog(url: root.appendingPathComponent("nonauth-\(n).log"))
            // Alternate CONNECT REP 02 and broad auth label — neither has strong outbound auth evidence.
            log.feed(Data((n % 2 == 1 ? Self.realConnectRejectedLine : Self.broadAuthLine).utf8))
            return XraySupervisor.LaunchSession(
                endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: UInt16(18210 + n)),
                diagnostics: log,
                isCurrent: { true }
            )
        }

        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil(timeout: 2.0) { launches.count >= 3 && rt.retryCount >= 3 })
        XCTAssertFalse(rt.holdForUser)
        XCTAssertNil(rt.lastSocksAuthRejection)
    }

    func testNativeTerminalErrorsStillHoldOnFirstAttempt() throws {
        for nativeCode in ["dns_hijack_fake_ip", "proxy_auth_failed"] {
            let root = makeRoot("cch-529-native-\(nativeCode)")
            let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
            let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, backoffDelay: 5.0)
            defer { rt.teardown(error: nil) }

            rt.probeHelperOverrideForTesting = try makeSequenceHelper(in: root, responses: [nativeCode])
            rt.startUpstreamSessionForTesting = { _, _ in
                let log = try XrayDiagnosticLog(url: root.appendingPathComponent("native.log"))
                log.feed(Data(Self.realAccountRejectedLine.utf8))
                return XraySupervisor.LaunchSession(
                    endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: 18250),
                    diagnostics: log,
                    isCurrent: { true }
                )
            }

            rt.connectNetwork(secret: secret, userInitiated: false)
            XCTAssertTrue(waitUntil { rt.holdForUser }, "\(nativeCode) must hold immediately")
            XCTAssertFalse(rt.reconnecting)
            XCTAssertNil(rt.lastSocksAuthRejection)
        }
    }

    // MARK: - 4. Streak clearing paths

    func testRejectThenProbeSuccessThenRejectClearsStreak() throws {
        let root = makeRoot("cch-529-clear-success")
        let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
        let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, backoffDelay: 5.0)
        defer { rt.teardown(error: nil) }

        rt.probeHelperOverrideForTesting = try makeSequenceHelper(
            in: root,
            responses: ["upstream_connect_failed", "ok", "upstream_connect_failed"]
        )
        let launches = AtomicCounter()
        rt.startUpstreamSessionForTesting = { _, _ in
            let n = launches.increment()
            let log = try XrayDiagnosticLog(url: root.appendingPathComponent("s-\(n).log"))
            if n != 2 { log.feed(Data(Self.realAccountRejectedLine.utf8)) }
            return XraySupervisor.LaunchSession(
                endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: UInt16(18300 + n)),
                diagnostics: log,
                isCurrent: { true }
            )
        }

        // 1st rejection -> streak armed.
        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil { rt.lastSocksAuthRejection != nil })
        let firstSession = rt.lastSocksAuthRejection?.childSessionID

        // Sample on main before setProxy can enqueue a gateway failure, which also clears the streak.
        let clearedByProbe = AtomicBox<Bool?>(nil)
        rt.onGatewaySetProxyForTesting = { [weak rt] _ in
            DispatchQueue.main.async { [weak rt] in
                guard let rt else { return }
                clearedByProbe.current = rt.pendingConnectProbe != nil && rt.lastSocksAuthRejection == nil
            }
        }
        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil {
            launches.count == 2 && rt.lastSocksAuthRejection == nil && rt.upstream?.port == 18302
                && clearedByProbe.current != nil
        })
        XCTAssertEqual(clearedByProbe.current, true)

        // Use the retry path to retire the previous gateway epoch without resetting the streak.
        rt.reconnectNow(userInitiated: false)
        XCTAssertTrue(waitUntil {
            launches.count == 3 && rt.lastSocksAuthRejection != nil && rt.lastSocksAuthRejection?.childSessionID != firstSession
        })
        XCTAssertFalse(rt.holdForUser)
    }

    func testRejectThenOrdinaryFailureThenRejectClearsStreak() throws {
        let root = makeRoot("cch-529-clear-ordinary")
        let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
        let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, backoffDelay: 5.0)
        defer { rt.teardown(error: nil) }

        rt.probeHelperOverrideForTesting = try makeSequenceHelper(
            in: root,
            responses: ["upstream_connect_failed", "upstream_connect_failed", "upstream_connect_failed"]
        )
        let launches = AtomicCounter()
        rt.startUpstreamSessionForTesting = { _, _ in
            let n = launches.increment()
            let log = try XrayDiagnosticLog(url: root.appendingPathComponent("o-\(n).log"))
            if n == 2 {
                log.feed(Data(Self.realConnectRejectedLine.utf8)) // ordinary failure, NOT auth
            } else {
                log.feed(Data(Self.realAccountRejectedLine.utf8))
            }
            return XraySupervisor.LaunchSession(
                endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: UInt16(18320 + n)),
                diagnostics: log,
                isCurrent: { true }
            )
        }

        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil { rt.lastSocksAuthRejection != nil })

        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil { launches.count == 2 && rt.lastSocksAuthRejection == nil })
        XCTAssertFalse(rt.holdForUser)

        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil { launches.count == 3 && rt.lastSocksAuthRejection != nil })
        XCTAssertFalse(rt.holdForUser)
    }

    func testAllResetTriggersClearStreakAndGenericPauseDoesNot() throws {
        let root = makeRoot("cch-529-clear-triggers")
        let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
        let (rt, _, _, instance) = try makeRuntime(root: root, secret: secret, backoffDelay: 5.0)
        defer { rt.teardown(error: nil) }

        func seedStreak() {
            rt.lastSocksAuthRejection = .init(
                vmID: instance,
                nodeReplacementGeneration: rt.nodeReplacementGeneration,
                hostPathEpoch: rt.hostRevocation.currentHostEpoch,
                childSessionID: UUID()
            )
        }

        // Generic pauseNetwork MUST NOT clear the streak (backoff uses pauseNetwork after 1st rejection).
        seedStreak()
        rt.pauseNetwork()
        XCTAssertNotNil(rt.lastSocksAuthRejection, "generic pauseNetwork must preserve consecutive auth streak")

        // Node replacement clears streak.
        seedStreak()
        rt.markNodeReplaced()
        XCTAssertNil(rt.lastSocksAuthRejection)

        // Sleep / path invalidation clears streak.
        seedStreak()
        let offline = NetworkChangeFilter.Signature(satisfied: false, interfaces: [])
        rt.hostNetworkInvalidated(offline, reason: .sleep)
        XCTAssertNil(rt.lastSocksAuthRejection)
        rt.hostNetworkRestored(NetworkChangeFilter.Signature(satisfied: true, interfaces: ["en0"]))
        rt.hostNetworkRecovered(hostEpoch: rt.hostRevocation.currentHostEpoch)

        // Authorized manual retry clears streak.
        seedStreak()
        rt.startUpstreamForTesting = { _, _ in throw CancellationError() }
        rt.reconnectNow(userInitiated: true)
        XCTAssertNil(rt.lastSocksAuthRejection)

        // Initial connect timeout clears streak.
        seedStreak()
        let token = UUID()
        let past = ContinuousClock.now - .seconds(1)
        rt.initialConnectAttempt = .init(vmID: instance, requestToken: token, generation: rt.netGeneration, deadline: past)
        rt.handleInitialConnectTimeout(vmID: instance, requestToken: token, generation: rt.netGeneration, now: .now)
        XCTAssertNil(rt.lastSocksAuthRejection)

        // Unexpected Xray exit clears streak.
        rt.startUpstreamForTesting = nil
        rt.probeHelperOverrideForTesting = try makeSequenceHelper(in: root, responses: ["upstream_connect_failed"])
        let capturedExit = AtomicBox<(@Sendable (Int32) -> Void)?>(nil)
        let probeGate = DispatchSemaphore(value: 0)
        let blockerHelper = try writeHelper(in: root, script: "#!/bin/sh\nsleep 10\n")
        rt.probeHelperOverrideForTesting = blockerHelper
        rt.startUpstreamSessionForTesting = { _, onExit in
            capturedExit.current = onExit
            probeGate.signal()
            let log = try XrayDiagnosticLog(url: root.appendingPathComponent("exit.log"))
            return XraySupervisor.LaunchSession(
                endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: 18350),
                diagnostics: log,
                isCurrent: { true }
            )
        }
        seedStreak()
        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertEqual(probeGate.wait(timeout: .now() + 2), .success)
        capturedExit.current?(9)
        XCTAssertTrue(waitUntil { rt.lastSocksAuthRejection == nil })

        // Teardown clears streak.
        seedStreak()
        rt.teardown(error: nil)
        XCTAssertNil(rt.lastSocksAuthRejection)
    }

    // MARK: - 5. Two-hop & non-SOCKS5 never trigger; Xray start failure never reads previous log

    func testTwoHopAndNonSOCKS5NeverTriggerSocksAuthPolicy() throws {
        let cases: [(String, ProxySecret)] = [
            ("two-hop", ProxySecret(exit: "socks5://u:p@192.0.2.10:1080", front: "vless://uuid@198.51.100.1:443")),
            ("vless", ProxySecret(exit: "vless://uuid@192.0.2.10:443")),
        ]
        for (name, secret) in cases {
            let root = makeRoot("cch-529-skip-\(name)")
            let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, backoffDelay: 0.05)
            defer { rt.teardown(error: nil) }

            rt.probeHelperOverrideForTesting = try makeSequenceHelper(
                in: root,
                responses: ["upstream_connect_failed", "upstream_connect_failed", "upstream_connect_failed"]
            )
            let launches = AtomicCounter()
            rt.startUpstreamSessionForTesting = { _, _ in
                let n = launches.increment()
                let log = try XrayDiagnosticLog(url: root.appendingPathComponent("skip-\(n).log"))
                log.feed(Data(Self.realAccountRejectedLine.utf8))
                return XraySupervisor.LaunchSession(
                    endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: UInt16(18400 + n)),
                    diagnostics: log,
                    isCurrent: { true }
                )
            }

            rt.connectNetwork(secret: secret, userInitiated: false)
            XCTAssertTrue(waitUntil(timeout: 2.0) { launches.count >= 3 && rt.retryCount >= 3 }, name)
            XCTAssertFalse(rt.holdForUser, "\(name) must not trigger single-hop SOCKS5 auth hold")
            XCTAssertNil(rt.lastSocksAuthRejection, name)
        }
    }

    func testXrayStartFailureDoesNotReadPreviousChildLog() throws {
        let root = makeRoot("cch-529-start-fail")
        let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
        let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, backoffDelay: 5.0)
        defer { rt.teardown(error: nil) }

        rt.probeHelperOverrideForTesting = try makeSequenceHelper(in: root, responses: ["upstream_connect_failed"])
        let launches = AtomicCounter()
        rt.startUpstreamSessionForTesting = { _, _ in
            let n = launches.increment()
            if n == 1 {
                let log = try XrayDiagnosticLog(url: root.appendingPathComponent("p1.log"))
                log.feed(Data(Self.realAccountRejectedLine.utf8))
                return XraySupervisor.LaunchSession(
                    endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: 18450),
                    diagnostics: log,
                    isCurrent: { true }
                )
            }
            throw XraySupervisor.Failure.exited(2)
        }

        // 1st attempt sets streak.
        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil { rt.lastSocksAuthRejection != nil })

        // 2nd attempt fails during Xray startup: must NOT reuse 1st log or holdForUser, and must clear streak.
        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil { launches.count == 2 && rt.lastSocksAuthRejection == nil })
        XCTAssertFalse(rt.holdForUser)
        XCTAssertTrue((rt.networkError ?? "").contains("网络组件异常退出"))
    }

    // MARK: - 6. Drain wait window & concurrency race safety

    func testAsyncLogArrivingDuringDrainWindowIsCapturedAndRaceCancelStopChildReplaceAreSafe() throws {
        // (a) Line arrives 40ms into a 150ms drain window -> captured and refined.
        do {
            let root = makeRoot("cch-529-drain-capture")
            let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
            let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, drainDelay: 0.15, backoffDelay: 5.0)
            defer { rt.teardown(error: nil) }

            rt.probeHelperOverrideForTesting = try makeSequenceHelper(in: root, responses: ["upstream_connect_failed"])
            rt.startUpstreamSessionForTesting = { _, _ in
                let log = try XrayDiagnosticLog(url: root.appendingPathComponent("delayed.log"))
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.04) {
                    log.feed(Data(Self.realAccountRejectedLine.utf8))
                }
                return XraySupervisor.LaunchSession(
                    endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: 18500),
                    diagnostics: log,
                    isCurrent: { true }
                )
            }

            rt.connectNetwork(secret: secret, userInitiated: false)
            XCTAssertTrue(waitUntil(timeout: 2.0) { rt.lastSocksAuthRejection != nil })
            XCTAssertEqual(rt.networkError, AccountRuntime.socksAuthRejectedRetryingFailure)
            XCTAssertFalse(rt.holdForUser)
        }

        // (b) Teardown during the drain window drops the stale callback cleanly.
        do {
            let root = makeRoot("cch-529-drain-teardown")
            let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
            let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, drainDelay: 0.3, backoffDelay: 5.0)
            defer { rt.teardown(error: nil) }

            let probeDone = root.appendingPathComponent("probe-done")
            rt.probeHelperOverrideForTesting = try writeHelper(in: root, script: """
            #!/bin/sh
            cat >/dev/null
            : > '\(probeDone.path)'
            printf '%s' '{"error_code":"upstream_connect_failed","message":"fail"}' >&2
            exit 1
            """)
            rt.startUpstreamSessionForTesting = { _, _ in
                let log = try XrayDiagnosticLog(url: root.appendingPathComponent("td.log"))
                log.feed(Data(Self.realAccountRejectedLine.utf8))
                return XraySupervisor.LaunchSession(
                    endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: 18510),
                    diagnostics: log,
                    isCurrent: { true }
                )
            }

            rt.connectNetwork(secret: secret, userInitiated: false)
            XCTAssertTrue(waitUntil(timeout: 2.0) { FileManager.default.fileExists(atPath: probeDone.path) })
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            rt.teardown(error: nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            XCTAssertEqual(rt.vmState, .stopped)
            XCTAssertNil(rt.networkError)
            XCTAssertFalse(rt.holdForUser)
            XCTAssertNil(rt.lastSocksAuthRejection)
        }

        // (c) Child identity flipping to false during the drain window drops the stale callback.
        do {
            let root = makeRoot("cch-529-drain-child-replaced")
            let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
            let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, drainDelay: 0.25, backoffDelay: 5.0)
            defer { rt.teardown(error: nil) }

            let childAlive = AtomicBox(true)
            rt.probeHelperOverrideForTesting = try writeHelper(in: root, script: """
            #!/bin/sh
            cat >/dev/null
            printf '%s' '{"error_code":"upstream_connect_failed","message":"fail"}' >&2
            exit 1
            """)
            rt.startUpstreamSessionForTesting = { _, _ in
                let log = try XrayDiagnosticLog(url: root.appendingPathComponent("replaced.log"))
                log.feed(Data(Self.realAccountRejectedLine.utf8))
                return XraySupervisor.LaunchSession(
                    endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: 18520),
                    diagnostics: log,
                    // Current when the drain window opens, replaced at the next check.
                    isCurrent: {
                        defer { childAlive.current = false }
                        return childAlive.current
                    }
                )
            }

            rt.connectNetwork(secret: secret, userInitiated: false)
            XCTAssertTrue(waitUntil(timeout: 2.0) { !childAlive.current })
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            XCTAssertNil(rt.lastSocksAuthRejection)
            XCTAssertNil(rt.networkError)
            XCTAssertFalse(rt.holdForUser)
        }

        // (d) Manual reconnectNow superseding the attempt during the drain window drops the stale callback
        //     without corrupting the new attempt.
        do {
            let root = makeRoot("cch-529-drain-supersede")
            let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
            let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, drainDelay: 0.25, backoffDelay: 5.0)
            defer { rt.teardown(error: nil) }

            let launches = AtomicCounter()
            let probe1Done = root.appendingPathComponent("probe1-done")
            // Dispatch response by proxy port so attempt 1 always fails and attempt 2 always succeeds
            // without any shared counter-file race.
            rt.probeHelperOverrideForTesting = try writeHelper(in: root, script: """
            #!/bin/sh
            req=$(cat)
            case "$req" in
            *18531*)
              : > '\(probe1Done.path)'
              printf '%s' '{"error_code":"upstream_connect_failed","message":"fail1"}' >&2
              exit 1
              ;;
            *)
              printf '%s' '{"ip":"203.0.113.42","location":"Tokyo","isp":"ExampleISP","latency_ms":18}'
              exit 0
              ;;
            esac
            """)
            rt.startUpstreamSessionForTesting = { _, _ in
                let n = launches.increment()
                let log = try XrayDiagnosticLog(url: root.appendingPathComponent("sup-\(n).log"))
                if n == 1 {
                    log.feed(Data(Self.realAccountRejectedLine.utf8))
                }
                return XraySupervisor.LaunchSession(
                    endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: UInt16(18530 + n)),
                    diagnostics: log,
                    isCurrent: { launches.count == n }
                )
            }

            rt.connectNetwork(secret: secret, userInitiated: false)
            XCTAssertTrue(waitUntil(timeout: 2.0) { FileManager.default.fileExists(atPath: probe1Done.path) })
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            // Supersede while attempt 1 is in its drain window -> attempt 2 succeeds.
            rt.reconnectNow(userInitiated: true)
            XCTAssertTrue(waitUntil(timeout: 2.0) { launches.count == 2 && rt.upstream?.port == 18532 })
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            XCTAssertNil(rt.lastSocksAuthRejection, "stale superseded callback must not pollute state")
            XCTAssertFalse(rt.holdForUser)
        }
    }

    func testMixedTLSAndSocksAuthInRuntimePrioritizesTLSAndNeverHolds() throws {
        let root = makeRoot("cch-529-mixed-tls")
        let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
        let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, backoffDelay: 0.05)
        defer { rt.teardown(error: nil) }

        rt.probeHelperOverrideForTesting = try makeSequenceHelper(
            in: root,
            responses: ["upstream_connect_failed", "upstream_connect_failed", "upstream_connect_failed"]
        )
        let launches = AtomicCounter()
        rt.startUpstreamSessionForTesting = { _, _ in
            let n = launches.increment()
            let log = try XrayDiagnosticLog(url: root.appendingPathComponent("mixed-\(n).log"))
            log.feed(Data("[Error] reality: handshake failed\n".utf8))
            log.feed(Data(Self.realAccountRejectedLine.utf8))
            return XraySupervisor.LaunchSession(
                endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: UInt16(18560 + n)),
                diagnostics: log,
                isCurrent: { true }
            )
        }

        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil(timeout: 2.0) { launches.count >= 3 && rt.retryCount >= 3 })
        XCTAssertFalse(rt.holdForUser, "mixed TLS/REALITY evidence must prioritize TLS and never hold as SOCKS auth")
        XCTAssertNil(rt.lastSocksAuthRejection)
        XCTAssertTrue((rt.networkError ?? "").contains("TLS/REALITY"), "got: \(rt.networkError ?? "nil")")
    }

    func testAuthorizedManualRetryAfterHoldRecoversCleanly() throws {
        let root = makeRoot("cch-529-manual-recover")
        let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
        let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, backoffDelay: 0.05)
        defer { rt.teardown(error: nil) }

        rt.probeHelperOverrideForTesting = try makeSequenceHelper(
            in: root,
            responses: ["upstream_connect_failed", "upstream_connect_failed", "ok"]
        )
        let launches = AtomicCounter()
        rt.startUpstreamSessionForTesting = { _, _ in
            let n = launches.increment()
            let log = try XrayDiagnosticLog(url: root.appendingPathComponent("rec-\(n).log"))
            if n <= 2 { log.feed(Data(Self.realAccountRejectedLine.utf8)) }
            return XraySupervisor.LaunchSession(
                endpoint: UpstreamEndpoint(ipv4: "127.0.0.1", port: UInt16(18580 + n)),
                diagnostics: log,
                isCurrent: { true }
            )
        }

        rt.connectNetwork(secret: secret, userInitiated: false)
        XCTAssertTrue(waitUntil(timeout: 2.0) { rt.holdForUser })
        XCTAssertEqual(launches.count, 2)

        XCTAssertEqual(rt.networkNotice(), .authentication)
        // User fixes upstream and clicks Retry -> clears holdForUser and connects cleanly.
        rt.reconnectNow(userInitiated: true)
        XCTAssertEqual(rt.networkNotice(), .retrying)
        XCTAssertNil(rt.noticeState.problem)
        // The fake port refuses the probe, so automatic retries keep counting up right after the third launch.
        XCTAssertTrue(waitUntil(timeout: 2.0) { launches.count >= 3 && rt.upstream?.port == 18583 })
        XCTAssertFalse(rt.holdForUser)
        XCTAssertNil(rt.lastSocksAuthRejection)
    }

    // MARK: - 7. XraySupervisor per-child session binding & recheck isolation

    func testXraySupervisorLaunchBindsDistinctSessionsAndInvalidatesOldChild() throws {
        let root = makeRoot("cch-529-supervisor")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let supervisor = XraySupervisor(logURL: root.appendingPathComponent("xray.log"))
        defer { supervisor.stop() }

        let p1 = Process()
        p1.executableURL = URL(fileURLWithPath: "/bin/sh")
        p1.arguments = ["-c", "exec sleep 30"]
        let diag1 = try supervisor.launch(p1, config: Data())
        XCTAssertTrue(supervisor.isCurrentSession(diag1.sessionID))

        let p2 = Process()
        p2.executableURL = URL(fileURLWithPath: "/bin/sh")
        p2.arguments = ["-c", "exec sleep 30"]
        supervisor.stop()
        XCTAssertFalse(supervisor.isCurrentSession(diag1.sessionID))

        let diag2 = try supervisor.launch(p2, config: Data())
        XCTAssertNotEqual(diag1.sessionID, diag2.sessionID)
        XCTAssertFalse(supervisor.isCurrentSession(diag1.sessionID))
        XCTAssertTrue(supervisor.isCurrentSession(diag2.sessionID))
    }

    func testPeriodicAndManualRecheckDoNotUseLongLivedXrayDiagnostics() throws {
        let root = makeRoot("cch-529-recheck-isolated")
        let secret = ProxySecret(exit: "socks5://u:p@192.0.2.10:1080")
        let (rt, _, _, _) = try makeRuntime(root: root, secret: secret, backoffDelay: 5.0)
        defer { rt.teardown(error: nil) }

        // Put a real Xray child with strong auth rejection in the supervisor's long-lived diagnostics.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "printf '%s\\n' '\(Self.realAccountRejectedLine.trimmingCharacters(in: .newlines))'; exec sleep 30"]
        let diag = try rt.xray.launch(p, config: Data())
        defer { rt.xray.stop() }
        XCTAssertTrue(waitUntil { diag.strongEvidence.contains(.socksAccountRejected) })

        rt.setUpstreamForTesting(UpstreamEndpoint(ipv4: "127.0.0.1", port: 18600))
        rt.setNetConnectedForTesting(true)
        rt.probeHelperOverrideForTesting = try makeSequenceHelper(
            in: root,
            responses: ["upstream_connect_failed", "upstream_connect_failed"]
        )

        // Periodic recheck failure must stay ignored (transient) and NOT hold using old Xray diagnostics.
        var periodicResult: String? = "unset"
        rt.recheck(trigger: .periodic) { periodicResult = $0 }
        XCTAssertTrue(waitUntil { periodicResult == nil })
        XCTAssertFalse(rt.holdForUser)
        XCTAssertNil(rt.lastSocksAuthRejection)

        // Manual recheck failure must trigger ordinary reconnect, NOT holdForUser.
        var manualResult: String? = nil
        rt.recheck(trigger: .manual) { manualResult = $0 }
        XCTAssertTrue(waitUntil { manualResult != nil })
        XCTAssertFalse(rt.holdForUser)
        XCTAssertNil(rt.lastSocksAuthRejection)
    }
}

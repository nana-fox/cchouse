import AppKit
import CCHCore
import CCHGateway
import Darwin
import Foundation
import Virtualization
import XCTest
@testable import CCHouseKit

/// Minimal loopback SOCKS5 + DNS-over-TCP responder so real `libcch_gateway.a` completes
/// its admission probe and transitions to `.connected` in unit tests without any external network.
private final class InitialConnectLoopbackSocksDNSServer: @unchecked Sendable {
    let port: UInt16
    private let listenerFD: Int32
    private let lock = NSLock()
    private var stopped = false
    private var acceptedFDs: [Int32] = []
    private let queue = DispatchQueue(label: "test.initconnect.socks5", attributes: .concurrent)

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 && listen(fd, 32) == 0
            }
        }
        guard ok else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        self.listenerFD = fd
        self.port = UInt16(bigEndian: addr.sin_port)
        queue.async { [weak self] in self?.acceptLoop() }
    }

    deinit { stop() }

    func stop() {
        let (clients, listener): ([Int32], Int32?) = lock.withLock {
            guard !stopped else { return ([], nil) }
            stopped = true
            return (acceptedFDs, listenerFD)
        }
        // Only signal shutdown on client sockets; `serve(_:)` owns closing each client FD once.
        for fd in clients {
            shutdown(fd, SHUT_RDWR)
        }
        if let listener {
            shutdown(listener, SHUT_RDWR)
            close(listener)
        }
    }

    private func acceptLoop() {
        while true {
            let client = accept(listenerFD, nil, nil)
            if client < 0 {
                if lock.withLock({ stopped }) { return }
                continue
            }
            let keep = lock.withLock { () -> Bool in
                guard !stopped else { return false }
                acceptedFDs.append(client)
                return true
            }
            guard keep else {
                close(client)
                return
            }
            queue.async { [weak self] in self?.serve(client) }
        }
    }

    private func readExact(_ fd: Int32, count: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = buf.withUnsafeMutableBytes { ptr in
                recv(fd, ptr.baseAddress!.advanced(by: got), count - got, 0)
            }
            if n <= 0 { return nil }
            got += n
        }
        return buf
    }

    private func sendAll(_ fd: Int32, bytes: [UInt8]) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { ptr in
                send(fd, ptr.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
            }
            if n <= 0 { return false }
            sent += n
        }
        return true
    }

    private func serve(_ fd: Int32) {
        defer {
            lock.withLock { acceptedFDs.removeAll { $0 == fd } }
            close(fd)
        }
        var nosig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        guard let head = readExact(fd, count: 2), head[0] == 0x05 else { return }
        guard readExact(fd, count: Int(head[1])) != nil else { return }
        guard sendAll(fd, bytes: [0x05, 0x00]) else { return }
        guard let req = readExact(fd, count: 4), req[0] == 0x05, req[1] == 0x01 else { return }
        let dstLen: Int
        switch req[3] {
        case 0x01: dstLen = 4
        case 0x04: dstLen = 16
        case 0x03:
            guard let l = readExact(fd, count: 1) else { return }
            dstLen = Int(l[0])
        default: return
        }
        guard readExact(fd, count: dstLen + 2) != nil else { return }
        guard sendAll(fd, bytes: [0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0]) else { return }
        while let lenBytes = readExact(fd, count: 2) {
            let msgLen = (Int(lenBytes[0]) << 8) | Int(lenBytes[1])
            guard msgLen >= 12, let query = readExact(fd, count: msgLen) else { return }
            var reply = query
            reply[2] = 0x81
            reply[3] = 0x80
            if reply.count >= 16 {
                let qtype = (UInt16(reply[reply.count - 4]) << 8) | UInt16(reply[reply.count - 3])
                if qtype == 1 {
                    reply[6] = 0x00
                    reply[7] = 0x01 // ANCOUNT = 1
                    reply.append(contentsOf: [
                        0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01,
                        0x00, 0x00, 0x00, 0x3C, 0x00, 0x04,
                        8, 8, 4, 4,
                    ])
                }
            }
            let rlen: [UInt8] = [UInt8((reply.count >> 8) & 0xff), UInt8(reply.count & 0xff)]
            guard sendAll(fd, bytes: rlen + reply) else { return }
        }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { self.storage = value }
    var value: T {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
    @discardableResult
    func modify<R>(_ body: (inout T) -> R) -> R {
        lock.withLock { body(&storage) }
    }
}

@MainActor
final class InitialConnectProjectionTests: XCTestCase {
    private var tempRoots: [URL] = []

    override func tearDownWithError() throws {
        for root in tempRoots {
            try? FileManager.default.removeItem(at: root)
        }
        tempRoots.removeAll()
    }

    private func makeRoot(_ prefix: String) -> URL {
        let root = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(8))")
        tempRoots.append(root)
        return root
    }

    private func closedLoopbackPort() -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
        }
        _ = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        return UInt16(bigEndian: a.sin_port)
    }

    private func writeHelper(in root: URL, script: String) throws -> URL {
        let url = root.appendingPathComponent("helper-\(UUID().uuidString.prefix(6)).sh")
        try Data(script.utf8).write(to: url)
        XCTAssertEqual(chmod(url.path, 0o700), 0)
        return url
    }

    private func makeFixedRuntime(
        root: URL,
        id rawID: String = "init516",
        baseline: AccountConfig.Probe? = nil
    ) throws -> (AccountRuntime, AccountStore, UUID) {
        let paths = CCHPaths(root: root)
        let secrets = MemorySecretStore()
        let store = AccountStore(paths: paths, secrets: secrets)
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID(rawID))
        let secret = ProxySecret(exit: "socks5://192.0.2.10:1080")
        let node = try NodeURI.parse(secret.exit).get()
        let cfg = AccountConfig(
            id: id, displayName: rawID, macAddress: "02:11:22:33:44:66",
            cpus: 2, memoryMiB: 2048, network: .fixedNode,
            proxy: AccountStore.proxyBlock(id: id, node: node, secret: secret),
            lastProbe: baseline,
            machineIdB64: VZGenericMachineIdentifier().dataRepresentation.base64EncodedString()
        )
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        try store.save(cfg)
        try secrets.save(secret, for: id)
        let rt = AccountRuntime(config: cfg, store: store)
        let instance = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        let gw = try rt.makeGateway(for: instance)
        rt.attachGatewayForTesting(gw)
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: instance, desktopReady: true)
        return (rt, store, instance)
    }

    private func waitUntil(timeout: Duration = .seconds(4), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }

    // MARK: 1. Unified non-recursive display projection, mutual exclusion & consumer alignment

    func testUnifiedDisplayProjectionPriorityAndConsumers() throws {
        let root = makeRoot("cch-516-proj")
        let probe = AccountConfig.Probe(
            ip: "203.0.113.10", location: "Tokyo, JP", isp: "ExampleISP",
            latencyMs: 2800, checkedAt: Date(timeIntervalSinceNow: -600)
        )
        let (rt, _, instance) = try makeFixedRuntime(root: root, baseline: probe)
        defer { rt.teardown(error: nil) }

        // Default blocked state without granted initial connect -> real disconnect.
        XCTAssertEqual(rt.phase, .pausedDisconnected)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .disconnected)
        XCTAssertTrue(rt.showsDisconnect)
        XCTAssertFalse(rt.showsConnecting)
        XCTAssertFalse(rt.showsWakeVerification)
        XCTAssertTrue(rt.showsGuestNetworkScrim)
        XCTAssertEqual(rt.accountStatus.dot, .disconnected)
        XCTAssertEqual(rt.accountStatus.short, AccountPhase.pausedDisconnected.label)

        // Grant initial connect attempt -> .connecting (neutral), still blocks guest & keeps AccountPhase == .pausedDisconnected.
        rt.initialConnectAttempt = .init(
            vmID: instance, requestToken: UUID(), generation: rt.netGeneration,
            deadline: ContinuousClock.now + .seconds(60)
        )
        XCTAssertEqual(rt.phase, .pausedDisconnected, "AccountPhase stays strictly 4-value paused_disconnected")
        XCTAssertEqual(rt.fixedNetworkDisplayState, .connecting)
        XCTAssertTrue(rt.showsConnecting)
        XCTAssertFalse(rt.showsDisconnect)
        XCTAssertFalse(rt.showsWakeVerification)
        XCTAssertTrue(rt.showsGuestNetworkScrim)
        XCTAssertEqual(rt.accountStatus.dot, .neutral)
        XCTAssertEqual(rt.accountStatus.short, "正在连接…")
        XCTAssertEqual(
            WorkspaceBanner.pick(disconnected: rt.showsDisconnect, wakeVerifying: rt.showsWakeVerification,
                                 connecting: rt.showsConnecting, error: rt.lastError, oauthPending: false),
            .connecting
        )

        // Overview NodeCard projection for .connecting and .wakeVerifying hides stale timestamp, latency & high-latency note.
        let connectingCard = NodeCard.fixedCardDisplay(pendingBinding: false, networkDisplay: .connecting, probe: probe)
        XCTAssertEqual(connectingCard.primaryText, "正在连接…")
        XCTAssertFalse(connectingCard.showsLastChecked)
        XCTAssertFalse(connectingCard.showsLatency)
        XCTAssertNil(NodeCard.highLatencyNote(mode: .fixedNode, probe: probe, pendingBinding: false, networkDisplay: .connecting))

        let wakeCard = NodeCard.fixedCardDisplay(pendingBinding: false, networkDisplay: .wakeVerifying, probe: probe)
        XCTAssertEqual(wakeCard.primaryText, WakeVerifyingBanner.message)
        XCTAssertFalse(wakeCard.showsLastChecked)
        XCTAssertFalse(wakeCard.showsLatency)
        XCTAssertNil(NodeCard.highLatencyNote(mode: .fixedNode, probe: probe, pendingBinding: false, networkDisplay: .wakeVerifying))

        let onlineCard = NodeCard.fixedCardDisplay(pendingBinding: false, networkDisplay: .none, probe: probe)
        XCTAssertEqual(onlineCard.primaryText, "203.0.113.10")
        XCTAssertTrue(onlineCard.showsLastChecked)
        XCTAssertTrue(onlineCard.showsLatency)
        XCTAssertEqual(
            NodeCard.highLatencyNote(mode: .fixedNode, probe: probe, pendingBinding: false, networkDisplay: .none),
            NodeCard.highLatencyMessage
        )

        // Sleep/wake verification takes priority over initial connect (#492 invariant).
        rt.hostOutageReason = .sleep
        rt.reconnecting = true
        XCTAssertEqual(rt.fixedNetworkDisplayState, .wakeVerifying)
        XCTAssertTrue(rt.showsWakeVerification)
        XCTAssertFalse(rt.showsConnecting)
        XCTAssertFalse(rt.showsDisconnect)
        XCTAssertTrue(rt.showsGuestNetworkScrim)
        XCTAssertEqual(rt.accountStatus.short, "正在核对出口…")

        // Terminal/explicit blocks (lastError, holdForUser, gatewayFlushFailed, non-sleep pendingHostPath) beat both neutral states.
        rt.lastError = "上游超时"
        XCTAssertEqual(rt.fixedNetworkDisplayState, .disconnected)
        rt.lastError = nil
        XCTAssertEqual(rt.fixedNetworkDisplayState, .wakeVerifying)

        rt.holdForUser = true
        XCTAssertEqual(rt.fixedNetworkDisplayState, .disconnected)
        rt.holdForUser = false

        rt.gatewayFlushFailed = true
        XCTAssertEqual(rt.fixedNetworkDisplayState, .disconnected)
        rt.gatewayFlushFailed = false

        rt.hostOutageReason = .network
        rt.pendingHostPath = .init(satisfied: false, interfaces: [])
        XCTAssertEqual(rt.fixedNetworkDisplayState, .disconnected)
        rt.pendingHostPath = nil
        rt.hostOutageReason = nil

        // Real failure while bootText != nil (guestStartup == .ready, desktop still loading) must NOT be mislabeled "正在连接…".
        rt.clearInitialConnect()
        rt.bootText = "正在启动…"
        rt.lastError = "连接失败"
        XCTAssertEqual(rt.fixedNetworkDisplayState, .disconnected)
        XCTAssertEqual(rt.accountStatus.dot, .disconnected)
        XCTAssertEqual(rt.accountStatus.short, AccountPhase.pausedDisconnected.label)
    }

    // MARK: 2. Initial connect stays neutral & coalesces redundant manual retry, then commits probe on .connected

    func testInitialConnectNeutralCoalescesManualRetryAndCommitsProbeOnConnected() async throws {
        let server = try InitialConnectLoopbackSocksDNSServer()
        defer { server.stop() }
        let root = makeRoot("cch-516-ok")
        let oldDate = Date(timeIntervalSinceNow: -3600)
        let baseline = AccountConfig.Probe(
            ip: "203.0.113.10", location: "Tokyo, JP", isp: "OldISP",
            latencyMs: 90, checkedAt: oldDate
        )
        let (rt, _, _) = try makeFixedRuntime(root: root, baseline: baseline)
        defer { rt.teardown(error: nil) }

        let gateFile = root.appendingPathComponent("release-probe")
        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        while [ ! -f "\(gateFile.path)" ]; do sleep 0.02; done
        echo '{"ok":true,"ip":"203.0.113.10","location":"Tokyo, JP","isp":"FreshISP","latency_ms":41}'
        """)
        let ep = UpstreamEndpoint(ipv4: "127.0.0.1", port: server.port, user: nil, pass: nil)
        rt.startUpstreamForTesting = { _, _ in ep }
        rt.probeHelperOverrideForTesting = helper

        let secret = ProxySecret(exit: "socks5://192.0.2.10:1080")
        rt.connectNetwork(secret: secret, userInitiated: false, initialIntent: true)

        XCTAssertEqual(rt.fixedNetworkDisplayState, .connecting)
        XCTAssertTrue(rt.showsConnecting)
        XCTAssertFalse(rt.showsDisconnect)
        XCTAssertTrue(rt.showsGuestNetworkScrim)
        XCTAssertTrue(rt.reconnecting)
        XCTAssertEqual(rt.retryCount, 0)
        XCTAssertFalse(rt.netConnected)
        XCTAssertEqual(rt.phase, .pausedDisconnected)

        // Zero-failure manual retry during initial connect must coalesce/ignore without advancing generation or retryCount.
        let genDuringInitial = rt.netGeneration
        let tokenDuringInitial = rt.initialConnectAttempt?.requestToken
        rt.reconnectNow(userInitiated: true)
        XCTAssertEqual(rt.netGeneration, genDuringInitial)
        XCTAssertEqual(rt.initialConnectAttempt?.requestToken, tokenDuringInitial)
        XCTAssertEqual(rt.retryCount, 0)
        XCTAssertNil(rt.pendingAcceptedIP)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .connecting)

        // Baseline must still be untouched before .connected.
        XCTAssertEqual(rt.config.lastProbe?.isp, "OldISP")
        XCTAssertNil(rt.liveProbe)

        // Release probe -> gateway arms -> .connected commits probe and clears initial connect.
        FileManager.default.createFile(atPath: gateFile.path, contents: Data())
        let connected = await waitUntil(timeout: .seconds(5)) { rt.netConnected }
        XCTAssertTrue(connected)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .none)
        XCTAssertNil(rt.initialConnectAttempt)
        XCTAssertNil(rt.pendingConnectProbe)
        XCTAssertEqual(rt.liveProbe?.isp, "FreshISP")
        XCTAssertEqual(rt.config.lastProbe?.isp, "FreshISP")
        XCTAssertEqual(rt.retryCount, 0)
        XCTAssertNil(rt.lastError)
    }

    // MARK: 3. Failed gateway first probe preserves baseline & never reverts to neutral on auto-retry

    func testGatewayFirstProbeFailurePreservesBaselineAndNeverRevertsToNeutral() async throws {
        let root = makeRoot("cch-516-fail")
        let oldDate = Date(timeIntervalSinceNow: -3600)
        let baseline = AccountConfig.Probe(
            ip: "203.0.113.10", location: "Tokyo, JP", isp: "BaselineISP",
            latencyMs: 55, checkedAt: oldDate
        )
        let (rt, _, _) = try makeFixedRuntime(root: root, baseline: baseline)
        defer { rt.teardown(error: nil) }

        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        echo '{"ok":true,"ip":"203.0.113.10","location":"Osaka, JP","isp":"NewUnverifiedISP","latency_ms":12}'
        """)
        let closedPort = closedLoopbackPort()
        let ep = UpstreamEndpoint(ipv4: "127.0.0.1", port: closedPort, user: nil, pass: nil)
        rt.startUpstreamForTesting = { _, _ in ep }
        rt.probeHelperOverrideForTesting = helper
        rt.reconnectBackoffDelayForTesting = 0.05

        let secret = ProxySecret(exit: "socks5://192.0.2.10:1080")
        rt.connectNetwork(secret: secret, userInitiated: false, initialIntent: true)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .connecting)

        // Gateway first probe fails against closed port -> transitions to red disconnect and retries automatically.
        let retried = await waitUntil(timeout: .seconds(5)) {
            rt.retryCount >= 2 && rt.fixedNetworkDisplayState == .disconnected
        }
        XCTAssertTrue(retried, "failed initial connect must transition to disconnect and auto-retry")
        XCTAssertNil(rt.initialConnectAttempt, "auto-retry must never reopen initial connect")
        XCTAssertFalse(rt.showsConnecting)
        XCTAssertTrue(rt.showsDisconnect)
        XCTAssertNil(rt.liveProbe, "failed attempt must not publish liveProbe")
        XCTAssertEqual(rt.config.lastProbe?.isp, "BaselineISP", "failed attempt must never overwrite baseline")
        XCTAssertEqual(rt.config.lastProbe?.checkedAt, oldDate)

        // Manual retry after real failure increments retryCount and keeps pluginNetworkPaused active.
        let beforeManual = rt.retryCount
        rt.reconnectNow(userInitiated: true)
        XCTAssertEqual(rt.retryCount, beforeManual + 1)
        XCTAssertTrue(rt.pluginNetworkPaused)
    }

    // MARK: 4. 60s monotonic initial-connect timeout has unique winner and schedules exactly one retry

    func testInitialConnectTimeoutPausesOldAttemptAndSchedulesSingleRetry() async throws {
        let root = makeRoot("cch-516-timeout")
        let (rt, _, _) = try makeFixedRuntime(root: root)
        defer { rt.teardown(error: nil) }

        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        sleep 10
        echo '{"ok":true,"ip":"203.0.113.10","location":"Tokyo, JP","isp":"SlowISP","latency_ms":50}'
        """)
        let setProxyCount = LockedBox(0)
        let ep = UpstreamEndpoint(ipv4: "127.0.0.1", port: 65000, user: nil, pass: nil)
        rt.startUpstreamForTesting = { _, _ in ep }
        rt.probeHelperOverrideForTesting = helper
        rt.probeSigkillGraceForTesting = 0.05
        rt.onGatewaySetProxyForTesting = { _ in setProxyCount.modify { $0 += 1 } }
        rt.initialConnectTimeoutForTesting = .milliseconds(150)
        rt.reconnectBackoffDelayForTesting = 10

        let secret = ProxySecret(exit: "socks5://192.0.2.10:1080")
        rt.connectNetwork(secret: secret, userInitiated: false, initialIntent: true)
        let initialGen = rt.netGeneration
        XCTAssertEqual(rt.fixedNetworkDisplayState, .connecting)

        let timedOut = await waitUntil(timeout: .seconds(2)) {
            rt.lastError == AccountRuntime.initialConnectTimeoutFailure
        }
        XCTAssertTrue(timedOut)
        XCTAssertNil(rt.initialConnectAttempt)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .disconnected)
        XCTAssertEqual(rt.retryCount, 1, "timeout must increment backoff attempts exactly once")
        XCTAssertEqual(rt.netGeneration, initialGen + 1, "timeout must revoke the timed-out generation once")
        XCTAssertEqual(setProxyCount.value, 0, "timed-out attempt must never arm setProxy")
        XCTAssertTrue(rt.reconnecting)
    }

    // MARK: 5. Hot-bind online enters neutral initial connect; offline hot-bind does not

    func testHotBindOnlineEntersConnectingAndOfflineHotBindStaysDisconnected() throws {
        let root = makeRoot("cch-516-hotbind")
        let (rt, _, _) = try makeFixedRuntime(root: root)
        defer { rt.teardown(error: nil) }

        rt.startUpstreamForTesting = { _, _ in throw CancellationError() }
        rt.lastError = "旧节点超时"

        let nextSecret = ProxySecret(exit: "socks5://198.51.100.20:1080")
        let nextNode = try NodeURI.parse(nextSecret.exit).get()
        try rt.applyNewNode(secret: nextSecret, node: nextNode, probe: nil)

        XCTAssertNil(rt.lastError, "online hot-bind must clear stale error from previous node")
        XCTAssertNotNil(rt.initialConnectAttempt)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .connecting)

        // Offline hot-bind must not start initial connect or timer; host recovery must use ordinary non-initial connect.
        rt.hostNetworkInvalidated(.init(satisfied: false, interfaces: []))
        XCTAssertNil(rt.initialConnectAttempt)
        let thirdSecret = ProxySecret(exit: "socks5://198.51.100.21:1080")
        let thirdNode = try NodeURI.parse(thirdSecret.exit).get()
        try rt.applyNewNode(secret: thirdSecret, node: thirdNode, probe: nil)

        XCTAssertNil(rt.initialConnectAttempt)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .disconnected)
        XCTAssertTrue(rt.lastError?.contains("等待这台 Mac 重新联网") == true)

        rt.hostNetworkRestored(.init(satisfied: true, interfaces: ["en0"]))
        rt.hostNetworkRecovered()
        XCTAssertNil(rt.initialConnectAttempt, "host recovery after offline bind must not reopen initial connect")
        XCTAssertEqual(rt.fixedNetworkDisplayState, .disconnected)
    }

    // MARK: 6. Exact pendingAcceptedIP: B->B passes on retry, B->C re-prompts, host change invalidates

    func testPendingAcceptedIPAllowsBToBAndBlocksBToC() async throws {
        let server = try InitialConnectLoopbackSocksDNSServer()
        defer { server.stop() }
        let closedPort = closedLoopbackPort()
        let root = makeRoot("cch-516-ip")
        let baseline = AccountConfig.Probe(
            ip: "203.0.113.10", location: "Tokyo, JP", isp: "BaseISP",
            latencyMs: 40, checkedAt: Date(timeIntervalSinceNow: -600)
        )
        let (rt, _, _) = try makeFixedRuntime(root: root, baseline: baseline)
        defer { rt.teardown(error: nil) }

        let ipFile = root.appendingPathComponent("observed-ip")
        try "198.51.100.20".write(to: ipFile, atomically: true, encoding: .utf8)
        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        IP=$(cat "\(ipFile.path)")
        echo "{\\"ok\\":true,\\"ip\\":\\"$IP\\",\\"location\\":\\"Osaka, JP\\",\\"isp\\":\\"NewISP\\",\\"latency_ms\\":35}"
        """)

        let attemptCounter = LockedBox(0)
        let setProxyCount = LockedBox(0)
        // Attempt 1 (auto-connect): drifts to B -> held before setProxy.
        // Attempt 2 (manual retry confirming B): returns closed port -> gateway fails -> triggers auto-retry.
        // Attempt 3 (auto-retry, still B): returns live server -> B->B succeeds without re-prompt!
        rt.startUpstreamForTesting = { _, _ in
            let n = attemptCounter.modify { $0 += 1; return $0 }
            let port: UInt16 = (n == 2) ? closedPort : server.port
            return UpstreamEndpoint(ipv4: "127.0.0.1", port: port, user: nil, pass: nil)
        }
        rt.probeHelperOverrideForTesting = helper
        rt.onGatewaySetProxyForTesting = { _ in setProxyCount.modify { $0 += 1 } }
        rt.reconnectBackoffDelayForTesting = 0.05

        let secret = ProxySecret(exit: "socks5://192.0.2.10:1080")
        rt.connectNetwork(secret: secret, userInitiated: false, initialIntent: true)

        let heldForB = await waitUntil(timeout: .seconds(4)) {
            rt.holdForUser && rt.lastError?.contains("198.51.100.20") == true
        }
        XCTAssertTrue(heldForB)
        XCTAssertEqual(setProxyCount.value, 0)
        XCTAssertEqual(rt.config.lastProbe?.ip, "203.0.113.10")

        // User confirms B via manual retry -> B fails gateway once, auto-retries as B->B, succeeds & commits B!
        rt.reconnectNow(userInitiated: true)
        let connectedB = await waitUntil(timeout: .seconds(5)) {
            rt.netConnected && rt.config.lastProbe?.ip == "198.51.100.20"
        }
        XCTAssertTrue(connectedB, "B->B retry chain must succeed without re-prompting")
        XCTAssertNil(rt.pendingAcceptedIP, "successful commit must clear pendingAcceptedIP")
        XCTAssertGreaterThanOrEqual(setProxyCount.value, 2)

        // Now test B->C: baseline is now 198.51.100.20; drift to B2 (198.51.100.21), user confirms B2,
        // gateway fails first try, second try observes C (198.51.100.22) -> MUST re-prompt & never setProxy for C!
        let probeCounter = LockedBox(0)
        let stepFile = root.appendingPathComponent("probe-step")
        try "0".write(to: stepFile, atomically: true, encoding: .utf8)
        let bcHelper = try writeHelper(in: root, script: """
        #!/bin/sh
        N=$(cat "\(stepFile.path)")
        N=$((N + 1))
        echo "$N" > "\(stepFile.path)"
        if [ "$N" -le 2 ]; then
          IP="198.51.100.21"
        else
          IP="198.51.100.22"
        fi
        echo "{\\"ok\\":true,\\"ip\\":\\"$IP\\",\\"location\\":\\"Nagoya, JP\\",\\"isp\\":\\"ISP\\",\\"latency_ms\\":30}"
        """)
        rt.probeHelperOverrideForTesting = bcHelper
        rt.startUpstreamForTesting = { _, _ in
            _ = probeCounter.modify { $0 += 1; return $0 }
            return UpstreamEndpoint(ipv4: "127.0.0.1", port: closedPort, user: nil, pass: nil)
        }
        let setProxyBeforeBC = setProxyCount.value

        rt.connectNetwork(secret: secret, userInitiated: false)
        let heldForB2 = await waitUntil(timeout: .seconds(4)) {
            rt.holdForUser && rt.lastError?.contains("198.51.100.21") == true
        }
        XCTAssertTrue(heldForB2)
        XCTAssertEqual(setProxyCount.value, setProxyBeforeBC)

        // User confirms B2 -> attempt 2 observes B2 & arms closedPort (1 setProxy, fails) -> attempt 3 observes C -> MUST hold for C!
        rt.reconnectNow(userInitiated: true)
        let heldForC = await waitUntil(timeout: .seconds(5)) {
            rt.holdForUser && rt.lastError?.contains("198.51.100.22") == true
        }
        XCTAssertTrue(heldForC, "B->C drift during retry chain must require fresh confirmation")
        XCTAssertEqual(setProxyCount.value, setProxyBeforeBC + 1, "C must never reach setProxy")
        XCTAssertNil(rt.pendingAcceptedIP)
        XCTAssertEqual(rt.config.lastProbe?.ip, "198.51.100.20", "failed B2 and rejected C must not overwrite baseline")
    }

    func testHostInvalidationAndNonExitRetryDoNotGrantAcceptedIP() throws {
        let root = makeRoot("cch-516-revoke-ip")
        let baseline = AccountConfig.Probe(
            ip: "203.0.113.10", location: "Tokyo, JP", isp: "BaseISP",
            latencyMs: 40, checkedAt: Date()
        )
        let (rt, _, instance) = try makeFixedRuntime(root: root, baseline: baseline)
        defer { rt.teardown(error: nil) }
        rt.startUpstreamForTesting = { _, _ in throw CancellationError() }

        // Confirm B, then host invalidation must immediately clear pendingAcceptedIP.
        rt.requireExitConfirmation(expected: "203.0.113.10", observed: "198.51.100.20")
        rt.reconnectNow(userInitiated: true)
        XCTAssertEqual(rt.pendingAcceptedIP?.exactIP, "198.51.100.20")
        rt.hostNetworkInvalidated(.init(satisfied: true, interfaces: ["en7"]))
        XCTAssertNil(rt.pendingAcceptedIP, "host path invalidation must revoke pendingAcceptedIP")

        // Flagged-exit manual retry must NOT create a pendingAcceptedIP.
        rt.pendingHostPath = nil
        rt.gatewayDidArm(4, generation: rt.netGeneration, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 4, instance: instance)
        XCTAssertTrue(rt.netConnected)
        XCTAssertTrue(rt.pauseNetworkForFlaggedExit(ip: "203.0.113.10", reason: .banned))
        rt.reconnectNow(userInitiated: true)
        XCTAssertNil(rt.pendingAcceptedIP, "flagged-exit manual retry must never blindly authorize IP drift")
    }

    // MARK: 7. .connected precondition checks (forwardingIsCurrent & early failure priority)

    func testConnectedRespectsForwardingIsCurrentAndEarlyFailureDiscardsPendingProbe() throws {
        let root = makeRoot("cch-516-gate")
        let baseline = AccountConfig.Probe(
            ip: "203.0.113.10", location: "Tokyo, JP", isp: "OldISP",
            latencyMs: 50, checkedAt: Date(timeIntervalSinceNow: -600)
        )
        let (rt, _, instance) = try makeFixedRuntime(root: root, baseline: baseline)
        defer { rt.teardown(error: nil) }

        let staged = ProxyProbe.Result(ip: "203.0.113.10", location: "Tokyo, JP", isp: "NewISP", latencyMs: 25)
        let gen = rt.netGeneration
        rt.pendingConnectProbe = .init(generation: gen, result: staged, sampledAt: Date())
        rt.gatewayDidArm(9, generation: gen, instance: instance)

        // Revoke forwarding off-main before .connected is delivered -> .connected must be ignored.
        rt.netGate.revokeForwarding(ifCurrent: gen)
        rt.gatewayStateChanged(.connected, epoch: 9, instance: instance)
        XCTAssertFalse(rt.netConnected)
        XCTAssertEqual(rt.config.lastProbe?.isp, "OldISP")

        // Early failure before gatewayDidArm must win and discard pendingConnectProbe.
        let nextGen = rt.netGate.advance()
        rt.pendingConnectProbe = .init(generation: nextGen, result: staged, sampledAt: Date())
        rt.gatewayStateChanged(.pausedDisconnected, epoch: 10, instance: instance)
        rt.gatewayDidArm(10, generation: nextGen, instance: instance)
        XCTAssertFalse(rt.netConnected)
        XCTAssertNil(rt.pendingConnectProbe)
        XCTAssertEqual(rt.config.lastProbe?.isp, "OldISP")
    }

    // MARK: 8. P1-1: Timeout uses advance(ifCurrent:) atomically so off-main revocation prevents double advance/backoff

    func testTimeoutLosesAtomicallyToOffMainRevocationWithoutDoubleAdvanceOrBackoff() throws {
        let root = makeRoot("cch-516-p1-1")
        let (rt, _, instance) = try makeFixedRuntime(root: root)
        defer { rt.teardown(error: nil) }

        let now = ContinuousClock.now
        let gen = rt.netGeneration
        let token = UUID()
        let deadline = now + .seconds(60)
        rt.initialConnectAttempt = .init(vmID: instance, requestToken: token, generation: gen, deadline: deadline)

        // Simulate off-main HostRevocationHandle.hostPathChanged revoking the gate first.
        rt.publishHostRevocation()
        let revokedOffMain = rt.hostRevocation.hostPathChanged(.init(epoch: 1, usable: true, revokes: true))
        XCTAssertTrue(revokedOffMain)
        let revokedGen = rt.netGeneration
        XCTAssertEqual(revokedGen, gen + 1)

        // Timeout fires after off-main revocation already advanced netGate.
        rt.handleInitialConnectTimeout(vmID: instance, requestToken: token, generation: gen, now: deadline)

        XCTAssertEqual(rt.netGeneration, revokedGen, "timeout must not advance netGate a second time")
        XCTAssertEqual(rt.retryCount, 0, "lost timeout must not increment reconnectBackoff")
        XCTAssertNil(rt.initialConnectAttempt, "stale matching initialConnectAttempt must be cleared")
        XCTAssertNil(rt.lastError, "lost timeout must not overwrite lastError with timeout failure")
    }

    // MARK: 9. P1-2: .connected synchronously checks off-main gateway flush failure before committing probe

    func testConnectedIgnoredWhenFlushFailedOffMainBeforeMainActorReconciles() throws {
        let root = makeRoot("cch-516-p1-2")
        let baseline = AccountConfig.Probe(
            ip: "203.0.113.10", location: "Tokyo, JP", isp: "BaselineISP",
            latencyMs: 45, checkedAt: Date(timeIntervalSinceNow: -600)
        )
        let (rt, _, instance) = try makeFixedRuntime(root: root, baseline: baseline)
        defer { rt.teardown(error: nil) }

        // Attach a real gateway whose onFlushFailure hasn't closed netGate yet (the exact race window
        // between Rust latching `flushLatch.failed` and the async queue closing netGate / setting gatewayFlushFailed).
        let gw = try Gateway { _ in }
        rt.attachGatewayForTesting(gw)

        let staged = ProxyProbe.Result(ip: "203.0.113.10", location: "Tokyo, JP", isp: "FreshISP", latencyMs: 18)
        let gen = rt.netGeneration
        rt.pendingConnectProbe = .init(generation: gen, result: staged, sampledAt: Date())
        rt.gatewayDidArm(11, generation: gen, instance: instance)

        // Trigger real Rust flushLatch failure while netGate is still open and main-actor gatewayFlushFailed is still false.
        let fd = gw.guestFD
        var receiveBuffer: Int32 = 1024
        XCTAssertEqual(setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<Int32>.size)), 0)
        let arp: [UInt8] = [
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 2, 0, 0, 0, 0, 2, 0x08, 0x06,
            0, 1, 0x08, 0, 6, 4, 0, 1, 2, 0, 0, 0, 0, 2, 10, 98, 0, 2,
            0, 0, 0, 0, 0, 0, 10, 98, 0, 1
        ]
        for _ in 0..<128 {
            XCTAssertEqual(arp.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }, arp.count)
        }
        let deadline = ContinuousClock.now + .seconds(1)
        var failure: Gateway.Failure?
        while failure == nil && ContinuousClock.now < deadline {
            failure = gw.pause()
            if failure == nil { usleep(10_000) }
        }
        XCTAssertEqual(failure, .flushFailed)
        XCTAssertTrue(gw.hasFlushFailed)
        XCTAssertTrue(rt.netGate.acceptsTraffic, "netGate is still open before async flush handler runs")
        XCTAssertFalse(rt.gatewayFlushFailed, "main-actor flag not reconciled yet")

        // Queued .connected arrives in this exact window -> must drop without persisting or going online.
        rt.gatewayStateChanged(.connected, epoch: 11, instance: instance)
        XCTAssertFalse(rt.netConnected)
        XCTAssertNil(rt.liveProbe)
        XCTAssertNil(rt.pendingConnectProbe)
        XCTAssertEqual(rt.config.lastProbe?.isp, "BaselineISP")
    }

    // MARK: 10. P2-3: 59s/60s/61s deadline boundary & late .connected arbitration under main-thread stall

    func testInitialConnectDeadline59_60_61AndLateConnectedArbitration() throws {
        let root = makeRoot("cch-516-deadline")
        let baseline = AccountConfig.Probe(
            ip: "203.0.113.10", location: "Tokyo, JP", isp: "OldISP",
            latencyMs: 50, checkedAt: Date(timeIntervalSinceNow: -600)
        )
        let (rt, _, instance) = try makeFixedRuntime(root: root, baseline: baseline)
        defer { rt.teardown(error: nil) }

        let t0 = ContinuousClock.now
        var fakeNow = t0
        rt.monotonicNowForTesting = { fakeNow }
        rt.reconnectBackoffDelayForTesting = 10

        // Case A: 59s (< 60s) -> early timeout call ignored; .connected at 59s wins and commits probe.
        let gen59 = rt.netGeneration
        let token59 = UUID()
        let deadline59 = t0 + .seconds(60)
        rt.initialConnectAttempt = .init(vmID: instance, requestToken: token59, generation: gen59, deadline: deadline59)
        let staged59 = ProxyProbe.Result(ip: "203.0.113.10", location: "Tokyo, JP", isp: "ISP59", latencyMs: 22)
        rt.pendingConnectProbe = .init(generation: gen59, result: staged59, sampledAt: Date())
        rt.gatewayDidArm(21, generation: gen59, instance: instance)

        fakeNow = t0 + .seconds(59)
        rt.handleInitialConnectTimeout(vmID: instance, requestToken: token59, generation: gen59, now: fakeNow)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .connecting, "59s must not expire 60s deadline")
        XCTAssertEqual(rt.retryCount, 0)

        rt.gatewayStateChanged(.connected, epoch: 21, instance: instance)
        XCTAssertTrue(rt.netConnected, ".connected at 59s must win")
        XCTAssertEqual(rt.config.lastProbe?.isp, "ISP59")
        XCTAssertNil(rt.initialConnectAttempt)
        XCTAssertEqual(rt.retryCount, 0)

        // Case B: 60s (exact deadline, simulated main-thread stall so .connected runs before watchdog) -> deadline wins!
        rt.pauseNetwork()
        let gen60 = rt.netGeneration
        let token60 = UUID()
        let deadline60 = t0 + .seconds(60)
        rt.initialConnectAttempt = .init(vmID: instance, requestToken: token60, generation: gen60, deadline: deadline60)
        let staged60 = ProxyProbe.Result(ip: "203.0.113.10", location: "Tokyo, JP", isp: "ISP60Late", latencyMs: 20)
        rt.pendingConnectProbe = .init(generation: gen60, result: staged60, sampledAt: Date())
        rt.gatewayDidArm(22, generation: gen60, instance: instance)

        fakeNow = t0 + .seconds(60)
        rt.gatewayStateChanged(.connected, epoch: 22, instance: instance)
        XCTAssertFalse(rt.netConnected, "late .connected at 60s must lose to monotonic deadline")
        XCTAssertEqual(rt.lastError, AccountRuntime.initialConnectTimeoutFailure)
        XCTAssertEqual(rt.retryCount, 1)
        XCTAssertEqual(rt.netGeneration, gen60 + 1)
        XCTAssertEqual(rt.config.lastProbe?.isp, "ISP59", "late .connected must not persist probe")
        XCTAssertNil(rt.initialConnectAttempt)

        // Subsequent watchdog tick for token60 must be a no-op (no double backoff).
        rt.handleInitialConnectTimeout(vmID: instance, requestToken: token60, generation: gen60, now: t0 + .seconds(61))
        XCTAssertEqual(rt.retryCount, 1)

        // Case C: 61s (> 60s) -> late .connected also loses identically.
        rt.resetReconnectBackoff()
        rt.lastError = nil
        rt.pauseNetwork()
        let gen61 = rt.netGeneration
        let token61 = UUID()
        rt.initialConnectAttempt = .init(vmID: instance, requestToken: token61, generation: gen61, deadline: t0 + .seconds(60))
        let staged61 = ProxyProbe.Result(ip: "203.0.113.10", location: "Tokyo, JP", isp: "ISP61Late", latencyMs: 19)
        rt.pendingConnectProbe = .init(generation: gen61, result: staged61, sampledAt: Date())
        rt.gatewayDidArm(23, generation: gen61, instance: instance)

        fakeNow = t0 + .seconds(61)
        rt.gatewayStateChanged(.connected, epoch: 23, instance: instance)
        XCTAssertFalse(rt.netConnected, "late .connected at 61s must lose to monotonic deadline")
        XCTAssertEqual(rt.lastError, AccountRuntime.initialConnectTimeoutFailure)
        XCTAssertEqual(rt.retryCount, 1)
        XCTAssertEqual(rt.config.lastProbe?.isp, "ISP59")
    }

    // MARK: 11. P2-3: Stale timer after hot-rebind with same IP & duplicate .connected idempotency

    func testStaleTimerIgnoredAfterHotRebindSameIPAndDuplicateConnectedCommitsOnce() throws {
        let root = makeRoot("cch-516-rebind-dup")
        let sameIP = "203.0.113.10"
        let baseline = AccountConfig.Probe(
            ip: sameIP, location: "Tokyo, JP", isp: "OldISP",
            latencyMs: 50, checkedAt: Date(timeIntervalSinceNow: -600)
        )
        let (rt, store, instance) = try makeFixedRuntime(root: root, baseline: baseline)
        defer { rt.teardown(error: nil) }

        let oldGen = rt.netGeneration
        let oldToken = UUID()
        rt.initialConnectAttempt = .init(vmID: instance, requestToken: oldToken, generation: oldGen,
                                         deadline: ContinuousClock.now + .seconds(60))

        // Hot-rebind to a replacement node that probes the exact same exit IP.
        let gateFile = root.appendingPathComponent("hold-rebind")
        let holdHelper = try writeHelper(in: root, script: """
        #!/bin/sh
        while [ ! -f "\(gateFile.path)" ]; do sleep 0.05; done
        echo '{"ok":true,"ip":"203.0.113.10","location":"Tokyo, JP","isp":"SameIPNewNode","latency_ms":25}'
        """)
        rt.probeHelperOverrideForTesting = holdHelper
        rt.startUpstreamForTesting = { _, _ in UpstreamEndpoint(ipv4: "127.0.0.1", port: 65001, user: nil, pass: nil) }

        let nextSecret = ProxySecret(exit: "socks5://198.51.100.30:1080")
        let nextNode = try NodeURI.parse(nextSecret.exit).get()
        let wizardProbe = ProxyProbe.Result(ip: sameIP, location: "Tokyo, JP", isp: "WizardISP", latencyMs: 40)
        try rt.applyNewNode(secret: nextSecret, node: nextNode, probe: wizardProbe)

        let newAttempt = try XCTUnwrap(rt.initialConnectAttempt)
        XCTAssertNotEqual(newAttempt.requestToken, oldToken)
        XCTAssertNotEqual(newAttempt.generation, oldGen)

        // Old timer fires well past deadline -> must NOT touch the hot-rebound attempt.
        rt.handleInitialConnectTimeout(vmID: instance, requestToken: oldToken, generation: oldGen,
                                       now: ContinuousClock.now + .seconds(120))
        XCTAssertEqual(rt.initialConnectAttempt, newAttempt)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .connecting)
        XCTAssertEqual(rt.retryCount, 0)
        XCTAssertNil(rt.lastError)

        // Duplicate .connected callbacks for the same epoch must persist config.lastProbe exactly once.
        let sampledAt = Date()
        let freshProbe = ProxyProbe.Result(ip: sameIP, location: "Tokyo, JP", isp: "CommittedOnceISP", latencyMs: 28)
        let currentGen = rt.netGeneration
        rt.pendingConnectProbe = .init(generation: currentGen, result: freshProbe, sampledAt: sampledAt)
        let diskGenBefore = try store.load(rt.id).generation
        rt.gatewayDidArm(31, generation: currentGen, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 31, instance: instance)
        XCTAssertTrue(rt.netConnected)
        XCTAssertEqual(try store.load(rt.id).generation, diskGenBefore + 1)
        XCTAssertEqual(rt.liveProbe?.checkedAt, sampledAt)
        XCTAssertNil(rt.pendingConnectProbe)

        // Second duplicate .connected must be completely idempotent (no second save, no probe change).
        rt.gatewayStateChanged(.connected, epoch: 31, instance: instance)
        XCTAssertTrue(rt.netConnected)
        XCTAssertEqual(try store.load(rt.id).generation, diskGenBefore + 1)
        XCTAssertEqual(rt.liveProbe?.checkedAt, sampledAt)
        FileManager.default.createFile(atPath: gateFile.path, contents: Data())
    }

    // MARK: 12. P2-4: Same-generation CancellationError clears initialConnectAttempt immediately

    func testSameGenerationCancellationErrorClearsInitialConnectState() async throws {
        let root = makeRoot("cch-516-cancel")
        let (rt, _, _) = try makeFixedRuntime(root: root)
        defer { rt.teardown(error: nil) }

        rt.startUpstreamForTesting = { _, _ in throw CancellationError() }
        let secret = ProxySecret(exit: "socks5://192.0.2.10:1080")
        rt.connectNetwork(secret: secret, userInitiated: false, initialIntent: true)
        XCTAssertNotNil(rt.initialConnectAttempt)

        let cleared = await waitUntil(timeout: .seconds(2)) {
            rt.initialConnectAttempt == nil
        }
        XCTAssertTrue(cleared, "same-generation CancellationError must clear initialConnectAttempt immediately")
        XCTAssertNil(rt.pendingConnectProbe)
        XCTAssertEqual(rt.retryCount, 0)
        XCTAssertFalse(rt.showsConnecting)
    }

    // MARK: 13. P2-6: ConnectingBanner suppressed while bootText overlay is active; real disconnect still surfaces

    func testConnectingBannerSuppressedDuringBootTextWhileDisconnectStillSurfaces() throws {
        let root = makeRoot("cch-516-boot-banner")
        let (rt, _, instance) = try makeFixedRuntime(root: root)
        defer { rt.teardown(error: nil) }

        rt.bootText = "正在启动…"
        rt.initialConnectAttempt = .init(
            vmID: instance, requestToken: UUID(), generation: rt.netGeneration,
            deadline: ContinuousClock.now + .seconds(60)
        )
        XCTAssertTrue(rt.showsConnecting)
        XCTAssertFalse(rt.showsConnectingBanner, "ConnectingBanner must not stack above BootOverlay")
        XCTAssertNil(
            WorkspaceBanner.pick(disconnected: rt.showsDisconnect, wakeVerifying: rt.showsWakeVerification,
                                 connecting: rt.showsConnectingBanner, error: rt.lastError, oauthPending: false)
        )

        // Real failure during bootText != nil still surfaces DisconnectBanner immediately.
        rt.lastError = "上游连接失败"
        XCTAssertTrue(rt.showsDisconnect)
        XCTAssertEqual(
            WorkspaceBanner.pick(disconnected: rt.showsDisconnect, wakeVerifying: rt.showsWakeVerification,
                                 connecting: rt.showsConnectingBanner, error: rt.lastError, oauthPending: false),
            .disconnect
        )

        // Clearing bootText with active initial connect reveals ConnectingBanner.
        rt.lastError = nil
        rt.bootText = nil
        XCTAssertTrue(rt.showsConnectingBanner)
        XCTAssertEqual(
            WorkspaceBanner.pick(disconnected: rt.showsDisconnect, wakeVerifying: rt.showsWakeVerification,
                                 connecting: rt.showsConnectingBanner, error: rt.lastError, oauthPending: false),
            .connecting
        )
    }
}

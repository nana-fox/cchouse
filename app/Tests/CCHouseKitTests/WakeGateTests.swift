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
private final class LoopbackSocksDNSServer: @unchecked Sendable {
    let port: UInt16
    private let listenerFD: Int32
    private let lock = NSLock()
    private var stopped = false
    private var acceptedFDs: [Int32] = []
    private let queue = DispatchQueue(label: "test.loopback.socks5", attributes: .concurrent)

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        // Accepted sockets inherit this. Once a probe has reset the connection, it can no longer be set on them.
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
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
        let toClose: [Int32] = lock.withLock {
            guard !stopped else { return [] }
            stopped = true
            let fds = acceptedFDs
            acceptedFDs.removeAll()
            return fds + [listenerFD]
        }
        for fd in toClose {
            shutdown(fd, SHUT_RDWR)
            close(fd)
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
        // 1. SOCKS5 greeting
        guard let head = readExact(fd, count: 2), head[0] == 0x05 else { return }
        let nmethods = Int(head[1])
        guard readExact(fd, count: nmethods) != nil else { return }
        guard sendAll(fd, bytes: [0x05, 0x00]) else { return }
        // 2. SOCKS5 CONNECT request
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
        // 3. DNS-over-TCP health probe loop
        while let lenBytes = readExact(fd, count: 2) {
            let msgLen = (Int(lenBytes[0]) << 8) | Int(lenBytes[1])
            guard msgLen >= 12, let query = readExact(fd, count: msgLen) else { return }
            var reply = query
            reply[2] = 0x81 // QR=1, RD=1, TC=0
            reply[3] = 0x80 // RA=1, RCODE=NOERROR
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

/// Thread-safe counter & path box for async test assertions.
private final class AtomicBox<T>: @unchecked Sendable {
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
final class WakeGateTests: XCTestCase {
    typealias Signature = NetworkChangeFilter.Signature
    private let wifi = Signature(satisfied: true, interfaces: ["en0"])
    private let wired = Signature(satisfied: true, interfaces: ["en7"])
    private let offline = Signature(satisfied: false, interfaces: [])

    private var tempRoots: [URL] = []

    override func tearDownWithError() throws {
        for root in tempRoots {
            try? FileManager.default.removeItem(at: root)
        }
        tempRoots.removeAll()
    }

    private func makeRoot(_ prefix: String = "cch-wg") -> URL {
        let root = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(8))")
        tempRoots.append(root)
        return root
    }

    private func writeHelper(in root: URL, script: String) throws -> URL {
        let url = root.appendingPathComponent("helper-\(UUID().uuidString.prefix(6)).sh")
        try Data(script.utf8).write(to: url)
        XCTAssertEqual(chmod(url.path, 0o700), 0)
        return url
    }

    private func addAccount(
        in store: AccountStore,
        id rawID: String,
        mode: NetworkMode,
        expectedIP: String = "203.0.113.10"
    ) throws -> AccountID {
        let id = try XCTUnwrap(AccountID(rawID))
        let proxy: AccountConfig.Proxy? = mode == .fixedNode
            ? .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                    keychainRef: AccountConfig.keychainRef(for: id))
            : nil
        let cfg = AccountConfig(
            id: id, displayName: rawID, macAddress: "02:00:00:00:00:33",
            cpus: 2, memoryMiB: 2048, network: mode, proxy: proxy,
            lastProbe: mode == .fixedNode
                ? .init(ip: expectedIP, location: "Tokyo, JP", isp: "ExampleISP", latencyMs: 50, checkedAt: Date())
                : nil,
            machineIdB64: VZGenericMachineIdentifier().dataRepresentation.base64EncodedString()
        )
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)
        try store.save(cfg)
        if mode == .fixedNode {
            try store.secrets.save(ProxySecret(exit: "socks5://192.0.2.10:1080"), for: id)
        }
        return id
    }

    private func bootOnline(
        _ rt: AccountRuntime,
        mode: NetworkMode,
        socksPort: UInt16? = nil,
        probeHelper: URL? = nil,
        setProxyCounter: AtomicBox<Int>? = nil
    ) throws -> UUID {
        let instance = rt.beginStartAttempt(mode: mode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: instance, desktopReady: true)
        rt.wakeClockSyncDelaysForTesting = [.zero]
        rt.guestClockSyncAttemptForTesting = { true }
        if mode == .fixedNode {
            let gw = try rt.makeGateway(for: instance)
            rt.attachGatewayForTesting(gw)
            if let socksPort {
                let ep = UpstreamEndpoint(ipv4: "127.0.0.1", port: socksPort, user: nil, pass: nil)
                rt.setUpstreamForTesting(ep)
                rt.startUpstreamForTesting = { _, _ in ep }
            }
            if let probeHelper {
                rt.probeHelperOverrideForTesting = probeHelper
            }
            if let setProxyCounter {
                rt.onGatewaySetProxyForTesting = { _ in
                    setProxyCounter.modify { $0 += 1 }
                }
            }
            rt.gatewayDidArm(4, generation: rt.hostRevocation.netGate.current)
            rt.gatewayStateChanged(.connected, epoch: 4, instance: instance)
        }
        return instance
    }

    private func waitUntil(timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }

    private func makeModel(
        root: URL,
        accounts: [(String, NetworkMode, String)],
        debounce: TimeInterval = 0.05,
        currentPath: AtomicBox<Signature>
    ) throws -> (AppModel, AccountStore) {
        _ = NSApplication.shared
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        for (rawID, mode, ip) in accounts {
            _ = try addAccount(in: store, id: rawID, mode: mode, expectedIP: ip)
        }
        let model = try AppModel(
            paths: paths,
            secrets: store.secrets,
            netWatcherDebounce: debounce,
            hostCurrentPathProvider: { currentPath.value }
        )
        return (model, store)
    }

    private func dispose(_ model: AppModel) {
        model.runtimes.forEach { $0.teardown(error: nil) }
        model.shutdownControl()
    }

    // MARK: 1. hostWillSleep revokes NetGate synchronously, disconnects, and drains gw.pause() before returning

    func testWillSleepRevokesSynchronouslyAndDrainsGatewayPauseBeforeBarrierReturns() throws {
        // Real loopback listener that accepts but never replies, so gateway admission probe stays open until pause().
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &addr) { ptr in
            try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(Darwin.bind(listener, $0, len), 0)
                XCTAssertEqual(getsockname(listener, $0, &len), 0)
                guard listen(listener, 8) == 0 else { throw POSIXError(.EADDRINUSE) }
            }
        }
        let listenPort = UInt16(bigEndian: addr.sin_port)

        let root = makeRoot("wg-1")
        let pathBox = AtomicBox(wifi)
        let (model, _) = try makeModel(root: root, accounts: [("fixed-sleep", .fixedNode, "203.0.113.10")], currentPath: pathBox)
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        let rt = try XCTUnwrap(model.runtime(AccountID("fixed-sleep")!))
        let instance = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        let gw = try rt.makeGateway(for: instance)
        rt.attachGatewayForTesting(gw)
        let armEpoch = try rt.hostRevocation.gatewayQueue.sync {
            try gw.setProxy(ipv4: "127.0.0.1", port: listenPort, user: nil, pass: nil)
        }
        rt.gatewayDidArm(armEpoch, generation: rt.hostRevocation.netGate.current)
        rt.gatewayStateChanged(.connected, epoch: armEpoch, instance: instance)

        let upstream = accept(listener, nil, nil)
        XCTAssertGreaterThanOrEqual(upstream, 0, "gateway admission probe must connect to listener")
        defer { close(upstream) }
        var tv = timeval(tv_sec: 0, tv_usec: 5_000)
        setsockopt(upstream, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buf = [UInt8](repeating: 0, count: 64)
        _ = recv(upstream, &buf, buf.count, 0) // drain SOCKS5 greeting

        let genBefore = rt.hostRevocation.netGate.current
        XCTAssertTrue(rt.netConnected)

        model.handleSystemWillSleep()

        // Immediately upon return from handleSystemWillSleep(): NetGate advanced, netConnected false, and gw.pause() finished.
        XCTAssertGreaterThan(rt.hostRevocation.netGate.current, genBefore)
        XCTAssertFalse(rt.netConnected)
        XCTAssertEqual(rt.hostOutageReason, .sleep)
        var probeBuf = [UInt8](repeating: 0, count: 64)
        let n = recv(upstream, &probeBuf, probeBuf.count, 0)
        XCTAssertTrue(n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK),
                      "gw.pause() must have already closed the upstream connection before the sleep barrier returned (n=\(n), errno=\(errno))")

        // Also verify the sleep gateway drain barrier is strictly bounded if gatewayQueue stalls.
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        rt.hostRevocation.gatewayQueue.async {
            entered.signal()
            _ = release.wait(timeout: .now() + .seconds(2))
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        model.sleepGatewayDrainTimeoutForTesting = 0.12
        let barrierStart = ContinuousClock.now
        model.handleSystemWillSleep()
        let barrierElapsed = ContinuousClock.now - barrierStart
        release.signal()
        XCTAssertGreaterThanOrEqual(barrierElapsed, .milliseconds(80))
        XCTAssertLessThan(barrierElapsed, .milliseconds(500))
    }

    // MARK: 2. Same-network wake with unchanged exit IP re-arms cleanly

    func testSameNetworkWakeWithMatchingIPRearmsCleanly() async throws {
        let server = try LoopbackSocksDNSServer()
        defer { server.stop() }
        let root = makeRoot("wg-2")
        let pathBox = AtomicBox(wifi)
        let (model, _) = try makeModel(root: root, accounts: [("fixed-same", .fixedNode, "203.0.113.10")], currentPath: pathBox)
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        echo '{"ok":true,"ip":"203.0.113.10","location":"Tokyo, JP","isp":"ExampleISP","latency_ms":42}'
        """)
        let setProxyCount = AtomicBox(0)
        let rt = try XCTUnwrap(model.runtime(AccountID("fixed-same")!))
        _ = try bootOnline(rt, mode: .fixedNode, socksPort: server.port, probeHelper: helper, setProxyCounter: setProxyCount)

        model.handleSystemWillSleep()
        XCTAssertFalse(rt.netConnected)
        XCTAssertEqual(setProxyCount.value, 0)

        model.handleSystemWake()
        let reconnected = await waitUntil(timeout: .seconds(4)) {
            rt.netConnected && rt.networkError == nil && rt.hostOutageReason == nil
        }
        XCTAssertTrue(reconnected, "same-network wake with unchanged IP must reconnect cleanly (err=\(String(describing: rt.networkError)))")
        XCTAssertEqual(setProxyCount.value, 1)
        XCTAssertFalse(rt.holdForUser)
    }

    // MARK: 3. Same-network wake with drifted exit IP requires confirmation and makes zero setProxy calls

    func testSameNetworkWakeWithDriftedIPNeverCallsSetProxy() async throws {
        let server = try LoopbackSocksDNSServer()
        defer { server.stop() }
        let root = makeRoot("wg-3")
        let pathBox = AtomicBox(wifi)
        let (model, _) = try makeModel(root: root, accounts: [("fixed-drift", .fixedNode, "203.0.113.10")], currentPath: pathBox)
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        echo '{"ok":true,"ip":"198.51.100.99","location":"Osaka, JP","isp":"ExampleISP","latency_ms":65}'
        """)
        let setProxyCount = AtomicBox(0)
        let rt = try XCTUnwrap(model.runtime(AccountID("fixed-drift")!))
        _ = try bootOnline(rt, mode: .fixedNode, socksPort: server.port, probeHelper: helper, setProxyCounter: setProxyCount)

        model.handleSystemWillSleep()
        XCTAssertFalse(rt.netConnected)

        model.handleSystemWake()
        let held = await waitUntil(timeout: .seconds(4)) {
            rt.holdForUser && rt.networkError?.contains("198.51.100.99") == true
        }
        XCTAssertTrue(held, "drifted IP must trigger requireExitConfirmation")
        XCTAssertFalse(rt.netConnected)
        XCTAssertEqual(setProxyCount.value, 0, "drifted exit IP must never call setProxy")
        XCTAssertFalse(rt.showsWakeVerification)
    }

    // MARK: 4. Missed willSleep (direct didWake) still revokes first and blocks drifted IP with zero setProxy

    func testMissedWillSleepDirectDidWakeStillRevokesAndBlocksDriftedIP() async throws {
        let server = try LoopbackSocksDNSServer()
        defer { server.stop() }
        let root = makeRoot("wg-4")
        let pathBox = AtomicBox(wifi)
        let (model, _) = try makeModel(root: root, accounts: [("fixed-missed", .fixedNode, "203.0.113.10")], currentPath: pathBox)
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        echo '{"ok":true,"ip":"198.51.100.88","location":"Osaka, JP","isp":"ExampleISP","latency_ms":70}'
        """)
        let setProxyCount = AtomicBox(0)
        let rt = try XCTUnwrap(model.runtime(AccountID("fixed-missed")!))
        _ = try bootOnline(rt, mode: .fixedNode, socksPort: server.port, probeHelper: helper, setProxyCounter: setProxyCount)
        let genBefore = rt.hostRevocation.netGate.current

        // Call handleSystemWake directly without prior handleSystemWillSleep.
        model.handleSystemWake()
        XCTAssertGreaterThan(rt.hostRevocation.netGate.current, genBefore, "missed willSleep must still revoke immediately on didWake")
        XCTAssertFalse(rt.netConnected)

        let held = await waitUntil(timeout: .seconds(4)) {
            rt.holdForUser && rt.networkError?.contains("198.51.100.88") == true
        }
        XCTAssertTrue(held)
        XCTAssertFalse(rt.netConnected)
        XCTAssertEqual(setProxyCount.value, 0, "missed willSleep + IP drift must never call setProxy")
    }

    // MARK: 5. Wake while host path is unavailable stays pending until usable path arrives

    func testWakeWithUnavailablePathStaysPendingUntilPathRestored() async throws {
        let server = try LoopbackSocksDNSServer()
        defer { server.stop() }
        let root = makeRoot("wg-5")
        let pathBox = AtomicBox(wifi)
        let (model, _) = try makeModel(root: root, accounts: [("fixed-offline-wake", .fixedNode, "203.0.113.10")], currentPath: pathBox)
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        let probeCount = AtomicBox(0)
        let marker = root.appendingPathComponent("probe-5.log")
        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        echo "p" >> "\(marker.path)"
        echo '{"ok":true,"ip":"203.0.113.10","location":"Tokyo, JP","isp":"ExampleISP","latency_ms":35}'
        """)
        let setProxyCount = AtomicBox(0)
        let rt = try XCTUnwrap(model.runtime(AccountID("fixed-offline-wake")!))
        _ = try bootOnline(rt, mode: .fixedNode, socksPort: server.port, probeHelper: helper, setProxyCounter: setProxyCount)

        model.handleSystemWillSleep()
        XCTAssertEqual(rt.hostOutageReason, .sleep)
        XCTAssertTrue(rt.showsWakeVerification)

        pathBox.value = offline
        model.handleSystemWake()

        // Waking while Mac has no usable path must escalate from neutral sleep verification to real
        // disconnect UI so the user is not stuck on a spinner without a retry button.
        XCTAssertEqual(rt.hostOutageReason, .network)
        XCTAssertFalse(rt.showsWakeVerification)
        XCTAssertEqual(
            WorkspaceBanner.pick(disconnected: rt.showsDisconnect, wakeVerifying: rt.showsWakeVerification,
                                 error: rt.lastError, browserOpened: false),
            .disconnect
        )
        XCTAssertEqual(rt.accountStatus.dot, .disconnected)

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(rt.netConnected)
        XCTAssertNotNil(rt.pendingHostPath)
        XCTAssertEqual(setProxyCount.value, 0)
        let probesBeforeRestore = (try? String(contentsOf: marker, encoding: .utf8))?.split(separator: "\n").count ?? 0
        XCTAssertEqual(probesBeforeRestore, 0, "must not probe while host path is unavailable")

        // Now host path becomes available.
        pathBox.value = wifi
        model.handleHostPathUpdateForTesting(wifi)
        let reconnected = await waitUntil(timeout: .seconds(4)) {
            rt.netConnected && rt.networkError == nil && rt.hostOutageReason == nil
        }
        XCTAssertTrue(reconnected)
        XCTAssertEqual(setProxyCount.value, 1)
        let probesAfterRestore = (try? String(contentsOf: marker, encoding: .utf8))?.split(separator: "\n").count ?? 0
        XCTAssertEqual(probesAfterRestore, 1)
        _ = probeCount
    }

    // MARK: 6. Transient upstream probe failure on wake backs off, retries with expectedIP check, fail-closed

    func testWakeTransientProbeFailureRetriesWithExpectedIPCheckAndLogsProbeFailure() async throws {
        let server = try LoopbackSocksDNSServer()
        defer { server.stop() }
        let root = makeRoot("wg-6")
        let pathBox = AtomicBox(wifi)
        let (model, store) = try makeModel(root: root, accounts: [("fixed-retry", .fixedNode, "203.0.113.10")], currentPath: pathBox)
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        let counterFile = root.appendingPathComponent("attempt.count")
        // Attempt 1: transient failure; Attempt 2: matching IP (or drift check verified before setProxy).
        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        n=0
        if [ -f "\(counterFile.path)" ]; then n=$(cat "\(counterFile.path)"); fi
        n=$((n + 1))
        echo "$n" > "\(counterFile.path)"
        if [ "$n" -eq 1 ]; then
          echo '{"code":"upstream_connect_failed","message":"上游暂不可达"}' >&2
          exit 1
        fi
        echo '{"ok":true,"ip":"198.51.100.77","location":"Osaka, JP","isp":"ExampleISP","latency_ms":55}'
        """)
        let setProxyCount = AtomicBox(0)
        let rt = try XCTUnwrap(model.runtime(AccountID("fixed-retry")!))
        _ = try bootOnline(rt, mode: .fixedNode, socksPort: server.port, probeHelper: helper, setProxyCounter: setProxyCount)
        rt.reconnectBackoffDelayForTesting = 0.05

        model.handleSystemWillSleep()
        model.handleSystemWake()

        // First attempt fails transiently -> logs connect_probe_failed, backoff retry runs -> second attempt sees drift -> holdForUser, 0 setProxy.
        let settled = await waitUntil(timeout: .seconds(4)) {
            rt.holdForUser && rt.networkError?.contains("198.51.100.77") == true
        }
        XCTAssertTrue(settled, "retry must re-check expectedIP and fail closed on drift")
        XCTAssertEqual(setProxyCount.value, 0, "transient failure + drifted retry must never call setProxy")
        XCTAssertFalse(rt.netConnected)
        XCTAssertGreaterThanOrEqual(rt.retryCount, 1)

        let logURL = store.paths.logsDir(rt.id).appendingPathComponent("network.log")
        let logText = NetworkEventLog.readSanitized(at: logURL) ?? ""
        XCTAssertTrue(logText.contains("net: connect_probe_failed"), logText)

        // Also check pure transient failure before second attempt does not falsely log exit_ip_changed.
        let root2 = makeRoot("wg-6b")
        let (model2, store2) = try makeModel(root: root2, accounts: [("fixed-retry-ok", .fixedNode, "203.0.113.10")], currentPath: pathBox)
        defer { dispose(model2) }
        model2.observeHostPathForTesting(wifi)
        let counterFile2 = root2.appendingPathComponent("attempt2.count")
        let helper2 = try writeHelper(in: root2, script: """
        #!/bin/sh
        n=0
        if [ -f "\(counterFile2.path)" ]; then n=$(cat "\(counterFile2.path)"); fi
        n=$((n + 1))
        echo "$n" > "\(counterFile2.path)"
        if [ "$n" -eq 1 ]; then
          echo '{"code":"upstream_connect_failed","message":"上游超时"}' >&2
          exit 1
        fi
        echo '{"ok":true,"ip":"203.0.113.10","location":"Tokyo, JP","isp":"ExampleISP","latency_ms":40}'
        """)
        let setProxyCount2 = AtomicBox(0)
        let rt2 = try XCTUnwrap(model2.runtime(AccountID("fixed-retry-ok")!))
        _ = try bootOnline(rt2, mode: .fixedNode, socksPort: server.port, probeHelper: helper2, setProxyCounter: setProxyCount2)
        rt2.reconnectBackoffDelayForTesting = 0.05

        model2.handleSystemWillSleep()
        model2.handleSystemWake()
        let recovered = await waitUntil(timeout: .seconds(4)) {
            rt2.netConnected && rt2.networkError == nil
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(setProxyCount2.value, 1)
        let logText2 = NetworkEventLog.readSanitized(at: store2.paths.logsDir(rt2.id).appendingPathComponent("network.log")) ?? ""
        XCTAssertTrue(logText2.contains("net: connect_probe_failed"), logText2)
        XCTAssertFalse(logText2.contains("net: exit_ip_changed"), logText2)
    }

    // MARK: 7. Rapid sleep/wake flapping: only final epoch applies; stale recovery & in-flight probe dropped with 0 setProxy

    func testRapidSleepWakeFlappingDropsStaleRecoveriesAndInFlightProbes() async throws {
        let server = try LoopbackSocksDNSServer()
        defer { server.stop() }
        let root = makeRoot("wg-7")
        let pathBox = AtomicBox(wifi)
        let (model, _) = try makeModel(root: root, accounts: [("fixed-flap", .fixedNode, "203.0.113.10")], debounce: 0.12, currentPath: pathBox)
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        let marker = root.appendingPathComponent("flap-probes.log")
        let gateFile = root.appendingPathComponent("probe-release.flag")
        // First probe waits until gateFile appears (simulating in-flight probe interrupted by a second sleep).
        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        echo "start" >> "\(marker.path)"
        i=0
        while [ ! -f "\(gateFile.path)" ] && [ "$i" -lt 80 ]; do
          sleep 0.02
          i=$((i + 1))
        done
        echo '{"ok":true,"ip":"203.0.113.10","location":"Tokyo, JP","isp":"ExampleISP","latency_ms":30}'
        """)
        let setProxyCount = AtomicBox(0)
        let rt = try XCTUnwrap(model.runtime(AccountID("fixed-flap")!))
        _ = try bootOnline(rt, mode: .fixedNode, socksPort: server.port, probeHelper: helper, setProxyCounter: setProxyCount)

        // Part A: sleep -> wake -> (within 120ms debounce) sleep -> wake: only the 2nd wake triggers a probe.
        model.handleSystemWillSleep()
        model.handleSystemWake()
        try await Task.sleep(for: .milliseconds(30))
        model.handleSystemWillSleep()
        model.handleSystemWake()

        // Wait until the single probe from wake #2 starts (still blocked on gateFile).
        let firstStarted = await waitUntil(timeout: .seconds(2)) {
            ((try? String(contentsOf: marker, encoding: .utf8))?.split(separator: "\n").count ?? 0) == 1
        }
        XCTAssertTrue(firstStarted)
        XCTAssertEqual(setProxyCount.value, 0)

        // Part B: Interrupt the in-flight probe with sleep #3, then release the old probe.
        model.handleSystemWillSleep()
        try Data("go".utf8).write(to: gateFile)
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertFalse(rt.netConnected, "in-flight probe superseded by sleep must not reconnect")
        XCTAssertEqual(setProxyCount.value, 0, "superseded in-flight probe must never call setProxy")
        let totalStarts = (try? String(contentsOf: marker, encoding: .utf8))?.split(separator: "\n").count ?? 0
        XCTAssertEqual(totalStarts, 1, "superseded wake #1 must never have started a probe")
    }

    // MARK: 8. holdForUser preserved across sleep/wake (both exit IP change and flagged exit)

    func testHoldForUserPreservedAcrossSleepWakeWithoutAutoReconnect() async throws {
        let server = try LoopbackSocksDNSServer()
        defer { server.stop() }
        let root = makeRoot("wg-8")
        let pathBox = AtomicBox(wifi)
        let (model, _) = try makeModel(
            root: root,
            accounts: [
                ("held-drift", .fixedNode, "203.0.113.10"),
                ("held-flagged", .fixedNode, "203.0.113.11"),
            ],
            currentPath: pathBox
        )
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        let marker = root.appendingPathComponent("held-probes.log")
        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        echo "p" >> "\(marker.path)"
        echo '{"ok":true,"ip":"203.0.113.10","location":"Tokyo, JP","isp":"ExampleISP","latency_ms":30}'
        """)
        let setProxyCount = AtomicBox(0)
        let driftRT = try XCTUnwrap(model.runtime(AccountID("held-drift")!))
        let flaggedRT = try XCTUnwrap(model.runtime(AccountID("held-flagged")!))
        _ = try bootOnline(driftRT, mode: .fixedNode, socksPort: server.port, probeHelper: helper, setProxyCounter: setProxyCount)
        _ = try bootOnline(flaggedRT, mode: .fixedNode, socksPort: server.port, probeHelper: helper, setProxyCounter: setProxyCount)

        driftRT.requireExitConfirmation(expected: "203.0.113.10", observed: "198.51.100.50")
        XCTAssertTrue(flaggedRT.pauseNetworkForFlaggedExit(ip: "203.0.113.11", reason: .banned))
        let driftErrBefore = try XCTUnwrap(driftRT.networkError)
        let flaggedErrBefore = try XCTUnwrap(flaggedRT.networkError)

        model.handleSystemWillSleep()
        XCTAssertFalse(driftRT.showsWakeVerification, "held account must not show neutral wake banner")
        XCTAssertFalse(flaggedRT.showsWakeVerification, "flagged-exit held account must not show neutral wake banner")
        model.handleSystemWake()

        try await Task.sleep(for: .milliseconds(250))

        XCTAssertTrue(driftRT.holdForUser)
        XCTAssertTrue(flaggedRT.holdForUser)
        XCTAssertFalse(driftRT.netConnected)
        XCTAssertFalse(flaggedRT.netConnected)
        XCTAssertEqual(driftRT.networkError, driftErrBefore)
        XCTAssertEqual(flaggedRT.networkError, flaggedErrBefore)
        XCTAssertEqual(setProxyCount.value, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "held accounts must not auto-probe on wake")
    }

    // MARK: 9. host_direct and offline only sync clock and do not touch network state

    func testHostDirectAndOfflineOnlySyncClockOnSleepWake() async throws {
        let root = makeRoot("wg-9")
        let pathBox = AtomicBox(wifi)
        let (model, store) = try makeModel(
            root: root,
            accounts: [
                ("acc-direct", .hostDirect, ""),
                ("acc-offline", .offline, ""),
            ],
            currentPath: pathBox
        )
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        let directRT = try XCTUnwrap(model.runtime(AccountID("acc-direct")!))
        let offlineRT = try XCTUnwrap(model.runtime(AccountID("acc-offline")!))
        _ = try bootOnline(directRT, mode: .hostDirect)
        _ = try bootOnline(offlineRT, mode: .offline)

        var synced: Set<AccountID> = []
        directRT.guestClockSyncAttemptForTesting = { synced.insert(directRT.id); return true }
        offlineRT.guestClockSyncAttemptForTesting = { synced.insert(offlineRT.id); return true }

        let directGateBefore = directRT.hostRevocation.netGate.current
        let offlineGateBefore = offlineRT.hostRevocation.netGate.current

        model.handleSystemWillSleep()
        model.handleSystemWake()

        let didSync = await waitUntil(timeout: .seconds(2)) { synced.count == 2 }
        XCTAssertTrue(didSync)
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(directRT.phase, .online)
        XCTAssertEqual(offlineRT.phase, .offline)
        XCTAssertNil(directRT.hostOutageReason)
        XCTAssertNil(offlineRT.hostOutageReason)
        XCTAssertNil(directRT.pendingHostPath)
        XCTAssertNil(offlineRT.pendingHostPath)
        XCTAssertEqual(directRT.hostRevocation.netGate.current, directGateBefore)
        XCTAssertEqual(offlineRT.hostRevocation.netGate.current, offlineGateBefore)
        XCTAssertNil(NetworkEventLog.readSanitized(at: store.paths.logsDir(directRT.id).appendingPathComponent("network.log")))
        XCTAssertNil(NetworkEventLog.readSanitized(at: store.paths.logsDir(offlineRT.id).appendingPathComponent("network.log")))
    }

    // MARK: 10. .stopping (including #480 wedged unconfirmed stop) ignores sleep/wake and preserves MediaOccupancy

    func testStoppingAndWedgedVMUnaffectedBySleepWakeAndKeepsMediaLock() async throws {
        let root = makeRoot("wg-10")
        let pathBox = AtomicBox(wifi)
        let (model, store) = try makeModel(
            root: root,
            accounts: [("fixed-wedged", .fixedNode, "203.0.113.10")],
            currentPath: pathBox
        )
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        final class StuckVM { var stopped = false }
        let stuck = StuckVM()
        defer {
            stuck.stopped = true
            MediaOccupancy.shared.refresh()
        }

        let rt = try XCTUnwrap(model.runtime(AccountID("fixed-wedged")!))
        let setProxyCount = AtomicBox(0)
        _ = try bootOnline(rt, mode: .fixedNode, setProxyCounter: setProxyCount)
        rt.stopGraceForTesting = 0.01
        rt.hardStopRetryLimitForTesting = .milliseconds(50)
        rt.hardStopRetryIntervalForTesting = 0.01
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(stuck),
            state: { stuck.stopped ? .stopped : .running },
            canStop: { true },
            stop: { completion in completion(RuntimeError("stuck")) }
        )

        var syncedClock = false
        rt.guestClockSyncAttemptForTesting = { syncedClock = true; return true }

        XCTAssertTrue(rt.stop(immediate: true))
        let wedged = await waitUntil(timeout: .seconds(2)) { rt.stopWedged }
        XCTAssertTrue(wedged)
        XCTAssertEqual(rt.vmState, .stopping)
        XCTAssertTrue(MediaOccupancy.shared.occupies(store.paths.accountDir(rt.id)))

        let gateBefore = rt.hostRevocation.netGate.current
        let errBefore = rt.lastError

        model.handleSystemWillSleep()
        model.handleSystemWake()
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(rt.vmState, .stopping)
        XCTAssertTrue(rt.stopWedged)
        XCTAssertTrue(MediaOccupancy.shared.occupies(store.paths.accountDir(rt.id)), "media occupancy lock must remain intact")
        XCTAssertEqual(rt.hostRevocation.netGate.current, gateBefore)
        XCTAssertEqual(rt.lastError, errBefore)
        XCTAssertEqual(setProxyCount.value, 0)
        XCTAssertFalse(syncedClock, "stopping VM must not sync guest clock on wake")
    }

    // MARK: 11. Multi-account concurrent wake (3 fixed_node + 1 host_direct): each fixed_node probes once independently

    func testMultiAccountConcurrentWakeVerifiesEachFixedNodeOnceWithoutCrossTalk() async throws {
        let server = try LoopbackSocksDNSServer()
        defer { server.stop() }
        let root = makeRoot("wg-11")
        let pathBox = AtomicBox(wifi)
        let (model, _) = try makeModel(
            root: root,
            accounts: [
                ("fixed-a", .fixedNode, "203.0.113.1"),
                ("fixed-b", .fixedNode, "203.0.113.2"),
                ("fixed-c", .fixedNode, "203.0.113.3"),
                ("direct-d", .hostDirect, ""),
            ],
            currentPath: pathBox
        )
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        let rtA = try XCTUnwrap(model.runtime(AccountID("fixed-a")!))
        let rtB = try XCTUnwrap(model.runtime(AccountID("fixed-b")!))
        let rtC = try XCTUnwrap(model.runtime(AccountID("fixed-c")!))
        let rtD = try XCTUnwrap(model.runtime(AccountID("direct-d")!))

        let logA = root.appendingPathComponent("probe-a.log")
        let logB = root.appendingPathComponent("probe-b.log")
        let logC = root.appendingPathComponent("probe-c.log")
        let helperA = try writeHelper(in: root, script: """
        #!/bin/sh
        echo "a" >> "\(logA.path)"
        echo '{"ok":true,"ip":"203.0.113.1","location":"Tokyo, JP","isp":"ISP-A","latency_ms":20}'
        """)
        let helperB = try writeHelper(in: root, script: """
        #!/bin/sh
        echo "b" >> "\(logB.path)"
        echo '{"ok":true,"ip":"198.51.100.222","location":"Seoul, KR","isp":"ISP-B","latency_ms":25}'
        """)
        let helperC = try writeHelper(in: root, script: """
        #!/bin/sh
        echo "c" >> "\(logC.path)"
        echo '{"ok":true,"ip":"203.0.113.3","location":"Singapore, SG","isp":"ISP-C","latency_ms":30}'
        """)

        let setProxyA = AtomicBox(0)
        let setProxyB = AtomicBox(0)
        let setProxyC = AtomicBox(0)
        _ = try bootOnline(rtA, mode: .fixedNode, socksPort: server.port, probeHelper: helperA, setProxyCounter: setProxyA)
        _ = try bootOnline(rtB, mode: .fixedNode, socksPort: server.port, probeHelper: helperB, setProxyCounter: setProxyB)
        _ = try bootOnline(rtC, mode: .fixedNode, socksPort: server.port, probeHelper: helperC, setProxyCounter: setProxyC)
        _ = try bootOnline(rtD, mode: .hostDirect)

        var synced: Set<AccountID> = []
        for rt in [rtA, rtB, rtC, rtD] {
            rt.guestClockSyncAttemptForTesting = { synced.insert(rt.id); return true }
        }

        model.handleSystemWillSleep()
        XCTAssertFalse(rtA.netConnected)
        XCTAssertFalse(rtB.netConnected)
        XCTAssertFalse(rtC.netConnected)
        XCTAssertEqual(rtD.phase, .online)

        model.handleSystemWake()

        let settled = await waitUntil(timeout: .seconds(5)) {
            rtA.netConnected && rtB.holdForUser && rtC.netConnected && synced.count == 4
        }
        XCTAssertTrue(settled, "all 3 fixed_node accounts and 1 host_direct must settle independently")
        XCTAssertTrue(rtA.netConnected)
        XCTAssertFalse(rtB.netConnected)
        XCTAssertTrue(rtB.networkError?.contains("198.51.100.222") == true)
        XCTAssertTrue(rtC.netConnected)
        XCTAssertEqual(rtD.phase, .online)

        XCTAssertEqual(setProxyA.value, 1)
        XCTAssertEqual(setProxyB.value, 0)
        XCTAssertEqual(setProxyC.value, 1)
        XCTAssertEqual((try? String(contentsOf: logA, encoding: .utf8))?.split(separator: "\n").count, 1)
        XCTAssertEqual((try? String(contentsOf: logB, encoding: .utf8))?.split(separator: "\n").count, 1)
        XCTAssertEqual((try? String(contentsOf: logC, encoding: .utf8))?.split(separator: "\n").count, 1)
    }

    // MARK: 12. Legacy 3s delayed wake recheck task is completely removed

    func testLegacyDelayedWakeRecheckTaskIsRemoved() async throws {
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit").standardizedFileURL
        let runtimeFiles = try FileManager.default.contentsOfDirectory(atPath: base.path)
            .filter { $0 == "AccountRuntime.swift" || ($0.hasPrefix("AccountRuntime+") && $0.hasSuffix(".swift")) }
        XCTAssertTrue(runtimeFiles.contains("AccountRuntime+Guest.swift"))
        let runtimeSrc = try runtimeFiles.map {
            try String(contentsOf: base.appendingPathComponent($0), encoding: .utf8)
        }.joined(separator: "\n")
        let policySrc = try String(contentsOf: base.appendingPathComponent("RecheckPolicy.swift"), encoding: .utf8)

        XCTAssertFalse(runtimeSrc.contains("wakeRecheckTask"))
        XCTAssertFalse(runtimeSrc.contains("wakeRecheckID"))
        XCTAssertFalse(runtimeSrc.contains("defaultWakeRecheckDelay"))
        XCTAssertFalse(runtimeSrc.contains("canRunWakeRecheck"))
        XCTAssertFalse(policySrc.contains("case wake"))

        // Behavioral check: calling runtime.handleHostWake() directly only syncs clock and triggers zero recheck probes.
        let root = makeRoot("wg-12")
        let pathBox = AtomicBox(wifi)
        let (model, _) = try makeModel(root: root, accounts: [("fixed-direct-wake", .fixedNode, "203.0.113.10")], currentPath: pathBox)
        defer { dispose(model) }
        let marker = root.appendingPathComponent("legacy-probe.log")
        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        echo "probed" >> "\(marker.path)"
        echo '{"ok":true,"ip":"198.51.100.99","location":"Osaka, JP","isp":"ExampleISP","latency_ms":50}'
        """)
        let rt = try XCTUnwrap(model.runtime(AccountID("fixed-direct-wake")!))
        _ = try bootOnline(rt, mode: .fixedNode, probeHelper: helper)
        var clockSynced = false
        rt.guestClockSyncAttemptForTesting = { clockSynced = true; return true }

        rt.handleHostWake()
        let synced = await waitUntil(timeout: .seconds(1)) { clockSynced }
        XCTAssertTrue(synced)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(rt.checking)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "handleHostWake() must not schedule any delayed recheck probe")
    }

    // MARK: 13. Network log records hostSleepGated (not hostNetworkInvalidated), weak-net counters unaffected, neutral wake banner

    func testSleepLogsHostSleepGatedKeepsWeakNetCleanAndShowsNeutralWakeBanner() async throws {
        let server = try LoopbackSocksDNSServer()
        defer { server.stop() }
        let root = makeRoot("wg-13")
        let pathBox = AtomicBox(wifi)
        let (model, store) = try makeModel(root: root, accounts: [("fixed-log", .fixedNode, "203.0.113.10")], debounce: 0.15, currentPath: pathBox)
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        let helper = try writeHelper(in: root, script: """
        #!/bin/sh
        echo '{"ok":true,"ip":"203.0.113.10","location":"Tokyo, JP","isp":"ExampleISP","latency_ms":30}'
        """)
        let rt = try XCTUnwrap(model.runtime(AccountID("fixed-log")!))
        _ = try bootOnline(rt, mode: .fixedNode, socksPort: server.port, probeHelper: helper)
        // Stale non-held error before sleep must be cleared on sleep gating so wake shows neutral banner.
        rt.networkError = "上次连接曾超时"

        model.handleSystemWillSleep()

        // During sleep / wake verification: neutral info banner + neutral status spec.
        XCTAssertNil(rt.networkError)
        XCTAssertEqual(rt.hostOutageReason, .sleep)
        XCTAssertTrue(rt.showsWakeVerification)
        XCTAssertEqual(
            WorkspaceBanner.pick(for: rt),
            .wakeVerifying
        )
        XCTAssertEqual(WakeVerifyingBanner.message, "正在核对出口…")
        XCTAssertEqual(rt.accountStatus.dot, .neutral)
        XCTAssertEqual(rt.accountStatus.short, "正在核对出口…")

        model.handleSystemWake()
        // Still neutral while debouncing & probing.
        XCTAssertTrue(rt.showsWakeVerification)

        let reconnected = await waitUntil(timeout: .seconds(4)) {
            rt.netConnected && rt.hostOutageReason == nil
        }
        XCTAssertTrue(reconnected)
        XCTAssertFalse(rt.showsWakeVerification)
        XCTAssertNil(WorkspaceBanner.pick(disconnected: rt.showsDisconnect, wakeVerifying: rt.showsWakeVerification,
                                          error: rt.lastError, browserOpened: false))

        let logURL = store.paths.logsDir(rt.id).appendingPathComponent("network.log")
        let sanitized = try XCTUnwrap(NetworkEventLog.readSanitized(at: logURL))
        XCTAssertTrue(sanitized.contains("net: host_sleep_gated"), sanitized)
        XCTAssertFalse(sanitized.contains("net: host_network_invalidated"), sanitized)
        XCTAssertTrue(NetworkEventLog.allLabels.contains("host_sleep_gated"))
        XCTAssertEqual(rt.recentXrayFailures, .empty)
        XCTAssertFalse(rt.networkDegraded)

        // If a real host network disconnect interrupts sleep verification, banner escalates to red disconnect.
        model.handleSystemWillSleep()
        XCTAssertTrue(rt.showsWakeVerification)
        model.handleSystemWake()
        model.observeHostPathForTesting(offline)
        XCTAssertEqual(rt.hostOutageReason, .network)
        XCTAssertFalse(rt.showsWakeVerification)
        XCTAssertEqual(
            WorkspaceBanner.pick(disconnected: rt.showsDisconnect, wakeVerifying: rt.showsWakeVerification,
                                 error: rt.lastError, browserOpened: false),
            .disconnect
        )
        XCTAssertEqual(rt.accountStatus.dot, .disconnected)
    }

    // MARK: 14. filter.last == nil boundary (before first NWPathMonitor callback): both willSleep and missed-willSleep didWake revoke

    func testSleepAndMissedWillSleepRevokeWithoutInitialPathBaseline() async throws {
        let server = try LoopbackSocksDNSServer()
        defer { server.stop() }
        let pathBox = AtomicBox(wifi)

        // Case A: willSleep before any path observation (filter.last == nil) -> revokes immediately, then wake verifies & reconnects.
        let rootA = makeRoot("wg-14a")
        let (modelA, _) = try makeModel(root: rootA, accounts: [("fixed-nobase-a", .fixedNode, "203.0.113.10")], currentPath: pathBox)
        defer { dispose(modelA) }
        // Deliberately do NOT call observeHostPathForTesting(wifi).
        let matchHelper = try writeHelper(in: rootA, script: """
        #!/bin/sh
        echo '{"ok":true,"ip":"203.0.113.10","location":"Tokyo, JP","isp":"ExampleISP","latency_ms":30}'
        """)
        let setProxyA = AtomicBox(0)
        let rtA = try XCTUnwrap(modelA.runtime(AccountID("fixed-nobase-a")!))
        _ = try bootOnline(rtA, mode: .fixedNode, socksPort: server.port, probeHelper: matchHelper, setProxyCounter: setProxyA)
        let genBeforeA = rtA.hostRevocation.netGate.current

        modelA.handleSystemWillSleep()
        XCTAssertGreaterThan(rtA.hostRevocation.netGate.current, genBeforeA, "willSleep with nil baseline must still revoke")
        XCTAssertFalse(rtA.netConnected)
        XCTAssertEqual(rtA.hostOutageReason, .sleep)

        modelA.handleSystemWake()
        let reconnectedA = await waitUntil(timeout: .seconds(4)) { rtA.netConnected && rtA.networkError == nil }
        XCTAssertTrue(reconnectedA)
        XCTAssertEqual(setProxyA.value, 1)

        // Case B: direct didWake (missed willSleep) before any path observation (filter.last == nil) -> revokes and blocks drifted IP.
        let rootB = makeRoot("wg-14b")
        let (modelB, _) = try makeModel(root: rootB, accounts: [("fixed-nobase-b", .fixedNode, "203.0.113.10")], currentPath: pathBox)
        defer { dispose(modelB) }
        let driftHelper = try writeHelper(in: rootB, script: """
        #!/bin/sh
        echo '{"ok":true,"ip":"198.51.100.71","location":"Osaka, JP","isp":"ExampleISP","latency_ms":50}'
        """)
        let setProxyB = AtomicBox(0)
        let rtB = try XCTUnwrap(modelB.runtime(AccountID("fixed-nobase-b")!))
        _ = try bootOnline(rtB, mode: .fixedNode, socksPort: server.port, probeHelper: driftHelper, setProxyCounter: setProxyB)
        let genBeforeB = rtB.hostRevocation.netGate.current

        modelB.handleSystemWake()
        XCTAssertGreaterThan(rtB.hostRevocation.netGate.current, genBeforeB, "missed willSleep with nil baseline must still revoke")
        XCTAssertFalse(rtB.netConnected)

        let heldB = await waitUntil(timeout: .seconds(4)) {
            rtB.holdForUser && rtB.networkError?.contains("198.51.100.71") == true
        }
        XCTAssertTrue(heldB)
        XCTAssertFalse(rtB.netConnected)
        XCTAssertEqual(setProxyB.value, 0)
    }

    // MARK: 15. Dark wake (Power Nap) path update during sleep cannot bypass real wake IP verification

    func testDarkWakePathUpdateDuringSleepCannotBypassWakeVerification() async throws {
        let server = try LoopbackSocksDNSServer()
        defer { server.stop() }
        let root = makeRoot("wg-15")
        let pathBox = AtomicBox(wifi)
        let (model, _) = try makeModel(root: root, accounts: [("fixed-darkwake", .fixedNode, "203.0.113.10")], currentPath: pathBox)
        defer { dispose(model) }
        model.observeHostPathForTesting(wifi)

        let driftHelper = try writeHelper(in: root, script: """
        #!/bin/sh
        echo '{"ok":true,"ip":"198.51.100.66","location":"Osaka, JP","isp":"ExampleISP","latency_ms":55}'
        """)
        let setProxyCount = AtomicBox(0)
        let rt = try XCTUnwrap(model.runtime(AccountID("fixed-darkwake")!))
        _ = try bootOnline(rt, mode: .fixedNode, socksPort: server.port, probeHelper: driftHelper, setProxyCounter: setProxyCount)

        // 1. Enter sleep: gate closes immediately.
        model.handleSystemWillSleep()
        XCTAssertFalse(rt.netConnected)
        XCTAssertEqual(setProxyCount.value, 0)

        // 2. Simulate Power Nap / dark wake delivering a satisfied path update while still sleep-gated.
        model.handleHostPathUpdateForTesting(wifi)
        model.observeHostPathForTesting(wifi)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(rt.netConnected, "dark wake path update must not bypass sleep gate")
        XCTAssertEqual(setProxyCount.value, 0)

        // 3. Real lid-open wake: must still run exit-IP verification and refuse drifted IP with zero setProxy calls.
        model.handleSystemWake()
        let held = await waitUntil(timeout: .seconds(4)) {
            rt.holdForUser && rt.networkError?.contains("198.51.100.66") == true
        }
        XCTAssertTrue(held, "real wake after dark wake must still verify exit IP and hold on drift")
        XCTAssertFalse(rt.netConnected)
        XCTAssertEqual(setProxyCount.value, 0)
    }
}

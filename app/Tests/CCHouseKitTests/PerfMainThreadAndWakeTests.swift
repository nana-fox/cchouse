import AppKit
import CCHCore
import CCHGateway
import Darwin
import Foundation
import Virtualization
import XCTest
@testable import CCHouseKit

@MainActor
final class PerfMainThreadAndWakeTests: XCTestCase {
    private var tempRoots: [URL] = []

    override func tearDownWithError() throws {
        for root in tempRoots {
            try? FileManager.default.removeItem(at: root)
        }
        tempRoots.removeAll()
    }

    private func makeFixture(id rawID: String = "perf-acc", network: NetworkMode = .fixedNode) throws -> (AccountRuntime, NetGate, AccountStore, UUID) {
        let root = URL(fileURLWithPath: "/tmp/cch-perf-\(UUID().uuidString.prefix(8))")
        tempRoots.append(root)
        try DataLayout.prepare(root)
        let store = AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        for d in [store.paths.baseDir, store.paths.accountsDir, store.paths.runDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let id = try XCTUnwrap(AccountID(rawID))
        let proxy: AccountConfig.Proxy? = network == .fixedNode
            ? .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                    keychainRef: AccountConfig.keychainRef(for: id))
            : nil
        let config = AccountConfig(
            id: id, displayName: "Perf \(rawID)", macAddress: "02:00:00:00:00:11",
            cpus: 2, memoryMiB: 2048, network: network, proxy: proxy,
            lastProbe: network == .fixedNode
                ? .init(ip: "203.0.113.10", location: "Tokyo, JP", isp: "ExampleISP", latencyMs: 50, checkedAt: Date())
                : nil,
            createdAt: Date(), machineIdB64: "AAAA"
        )
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)
        let saved = try store.save(config)
        let gate = NetGate()
        let runtime = AccountRuntime(config: saved, store: store, netGate: gate)
        let instance = runtime.beginStartAttempt(mode: network, bootLabel: nil, completion: nil)
        runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        if network == .fixedNode {
            runtime.gatewayDidArm(4, generation: gate.current)
            runtime.gatewayStateChanged(.connected, epoch: 4, instance: instance)
        }
        return (runtime, gate, store, instance)
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }

    private func writeFakeProbeHelper(in root: URL, script: String) throws -> URL {
        let url = root.appendingPathComponent("fake-nethelper-\(UUID().uuidString.prefix(6)).sh")
        try Data(script.utf8).write(to: url)
        XCTAssertEqual(chmod(url.path, 0o700), 0)
        return url
    }

    private func backpressureGateway(_ gateway: Gateway) {
        let fd = gateway.guestFD
        var receiveBuffer: Int32 = 1024
        XCTAssertEqual(setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer,
                                  socklen_t(MemoryLayout<Int32>.size)), 0)
        let arp: [UInt8] = [
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 2, 0, 0, 0, 0, 2, 0x08, 0x06,
            0, 1, 0x08, 0, 6, 4, 0, 1, 2, 0, 0, 0, 0, 2, 10, 98, 0, 2,
            0, 0, 0, 0, 0, 0, 10, 98, 0, 1
        ]
        for _ in 0..<128 {
            XCTAssertEqual(arp.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }, arp.count)
        }
    }

    /// M-36a: Repeated `presentation` reads must hit the cached `DesktopAppRegistration.Inspection`
    /// without re-reading disk; `beginVM`, `endVM`, and `refreshRegistration()` update the cache.
    func testDesktopAppsPresentationCachesInspectionAndRefreshesOnLifecycleAndExplicitRefresh() throws {
        let (rt, _, store, instance) = try makeFixture(id: "cache-acc", network: .hostDirect)
        defer { rt.teardown(error: nil) }

        let dir = store.paths.accountDir(rt.id)
        let disk = store.paths.disk(rt.id)
        try Data(count: 4096).write(to: disk)
        var reg = try DesktopAppRegistration.admitDevice(in: dir, root: store.paths.root, disk: DesktopDiskIdentity(disk: disk))
        reg.apps = [.init(version: "1.2.0", digest: String(repeating: "a", count: 64))]
        try reg.write(in: dir, root: store.paths.root)

        var inspectCalls = 0
        rt.desktopApps.registrationInspectorForTesting = { directory, diskURL, root in
            inspectCalls += 1
            return DesktopAppRegistration.inspect(in: directory, disk: diskURL, root: root)
        }

        // First read populates cache; subsequent 20 reads (simulating 0.5s clipboard ticks / renders) do 0 disk I/O.
        let first = rt.desktopApps.presentation
        XCTAssertEqual(first.installed?.version, "1.2.0")
        XCTAssertEqual(inspectCalls, 1)
        for _ in 0..<20 {
            let repeated = rt.desktopApps.presentation
            XCTAssertEqual(repeated.installed?.version, "1.2.0")
        }
        XCTAssertEqual(inspectCalls, 1, "Repeated presentation reads must not re-inspect disk")

        // Lifecycle transitions refresh once each.
        rt.desktopApps.beginVM(instance, disk: reg.disk, registration: reg, share: nil, metadata: nil, memoryMiB: 3072)
        XCTAssertEqual(inspectCalls, 2)
        for _ in 0..<10 {
            _ = rt.desktopApps.presentation
        }
        XCTAssertEqual(inspectCalls, 2)

        // Mutating disk.raw is picked up on explicit refresh or endVM.
        try Data(count: 8192).write(to: disk, options: .atomic)
        XCTAssertFalse(rt.desktopApps.presentation.diskMismatch, "Cache stays off disk until refresh")
        XCTAssertEqual(inspectCalls, 2)

        rt.desktopApps.refreshRegistration()
        XCTAssertEqual(inspectCalls, 3)
        XCTAssertTrue(rt.desktopApps.presentation.diskMismatch)
        XCTAssertEqual(inspectCalls, 3)

        rt.desktopApps.endVM()
        XCTAssertEqual(inspectCalls, 4)
        XCTAssertTrue(rt.desktopApps.presentation.diskMismatch)
        XCTAssertEqual(inspectCalls, 4)
    }

    /// M-36b: Revoking/pausing multiple accounts on `@MainActor` must not synchronously block the
    /// main thread behind each account's `gatewayQueue` FFI pause, while still revoking `NetGate`
    /// synchronously and draining all gateway pauses in parallel off-main.
    func testPauseNetworkAcrossMultipleAccountsDoesNotBlockMainActor() throws {
        var fixtures: [(AccountRuntime, NetGate, AccountStore, UUID)] = []
        defer { fixtures.forEach { $0.0.teardown(error: nil) } }

        for i in 0..<3 {
            let f = try makeFixture(id: "acc-\(i)")
            let gw = try f.0.makeGateway(for: f.3)
            f.0.attachGatewayForTesting(gw)
            fixtures.append(f)
        }

        // Hold each account's serial gatewayQueue busy for up to 2 s (signaled immediately after the assertion).
        let entered = DispatchGroup()
        let release = DispatchSemaphore(value: 0)
        for (rt, _, _, _) in fixtures {
            entered.enter()
            rt.hostRevocation.gatewayQueue.async {
                entered.leave()
                _ = release.wait(timeout: .now() + .seconds(2))
            }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)

        let started = ContinuousClock.now
        for (rt, _, _, _) in fixtures {
            rt.closeAdmission()
        }
        let mainElapsed = ContinuousClock.now - started

        // With gatewayQueue.sync this would block @MainActor for >= 2 s; async dispatch returns immediately.
        XCTAssertLessThan(mainElapsed, .milliseconds(500),
                          "pauseNetwork blocked @MainActor for \(mainElapsed)")
        for (rt, gate, _, _) in fixtures {
            XCTAssertFalse(gate.acceptsTraffic, "NetGate must be closed synchronously before returning")
            XCTAssertFalse(rt.netConnected)
        }

        for _ in fixtures { release.signal() }
        let drain = DispatchGroup()
        for (rt, _, _, _) in fixtures {
            _ = rt.enqueueNetworkDrainForQuit(into: drain)
        }
        XCTAssertEqual(drain.wait(timeout: .now() + 3), .success)
    }

    /// M-36b T3 safety: async `pauseNetwork()` must still propagate `.flushFailed` into `Gateway.hasFlushFailed`,
    /// `HostRevocationHandle`, and `recordGatewayFlushFailure`, blocking `setProxy` and `applyNewNode` re-arm.
    func testAsyncPauseNetworkDetectsGatewayFlushFailureAndBlocksRearm() throws {
        let (rt, gate, store, instance) = try makeFixture(id: "flush-fail")
        defer { rt.teardown(error: nil) }
        let gw = try rt.makeGateway(for: instance)
        rt.attachGatewayForTesting(gw)
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        try store.secrets.save(secret, for: rt.id)

        backpressureGateway(gw)
        let armed = gate.current
        rt.requireExitConfirmation(expected: "203.0.113.10", observed: "198.51.100.20")
        XCTAssertNotEqual(gate.current, armed, "NetGate must advance synchronously before async pause")
        XCTAssertFalse(rt.netConnected)

        let settled = expectation(description: "flush failure propagated to main actor")
        let deadline = ContinuousClock.now + .seconds(2)
        func pollUntilSettled() {
            if rt.lastError == AccountRuntime.gatewayFlushFailure {
                settled.fulfill()
                return
            }
            guard ContinuousClock.now < deadline else {
                settled.fulfill()
                return
            }
            rt.requireExitConfirmation(expected: "203.0.113.10", observed: "198.51.100.20")
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30)) { pollUntilSettled() }
        }
        pollUntilSettled()
        wait(for: [settled], timeout: 3)

        XCTAssertEqual(rt.lastError, AccountRuntime.gatewayFlushFailure)
        XCTAssertFalse(gate.acceptsTraffic)
        XCTAssertTrue(gw.hasFlushFailed)
        XCTAssertTrue(rt.hostRevocation.isFlushFailed(for: instance))
        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1", port: 1080, user: nil, pass: nil)) { error in
            XCTAssertEqual(error as? Gateway.Failure, .flushFailed)
        }

        // applyNewNode must not re-open NetGate once flush has failed for this VM.
        let replacement = ProxySecret(exit: "socks5://192.0.2.2:1080")
        try rt.applyNewNode(secret: replacement, node: try NodeURI.parse(replacement.exit).get(), probe: nil)
        XCTAssertFalse(gate.acceptsTraffic)
        XCTAssertEqual(rt.lastError, AccountRuntime.gatewayFlushFailure)
    }

    /// M-38a: Wake clock sync retries on bounded backoff (0s/1s/3s) until guestd acknowledges,
    /// stops immediately on confirmation, stops at the retry cap on repeated failures, and cancels on teardown.
    func testWakeRetriesGuestClockSyncUntilConfirmedAndCancelsOnTeardown() async throws {
        XCTAssertEqual(AccountRuntime.defaultWakeClockSyncDelays, [.zero, .seconds(1), .seconds(3)])
        XCTAssertEqual(AccountRuntime.defaultWakeRecheckDelay, .seconds(3))

        let (rt, _, _, _) = try makeFixture(id: "wake-clock", network: .hostDirect)
        defer { rt.teardown(error: nil) }
        rt.wakeClockSyncDelaysForTesting = [.zero, .milliseconds(25), .milliseconds(50)]

        // 1. Fails first attempt, confirms on second -> third attempt must never run.
        var attempts = 0
        rt.guestClockSyncAttemptForTesting = {
            attempts += 1
            return attempts >= 2
        }
        rt.handleHostWake()
        let reachedTwo = await waitUntil { attempts == 2 }
        XCTAssertTrue(reachedTwo)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(attempts, 2, "Must stop retrying immediately once guestd confirms sync_time")

        // 2. Always fails -> bounded to exactly 3 attempts (no infinite loop).
        attempts = 0
        rt.guestClockSyncAttemptForTesting = {
            attempts += 1
            return false
        }
        rt.handleHostWake()
        let reachedThree = await waitUntil { attempts == 3 }
        XCTAssertTrue(reachedThree)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(attempts, 3, "Must stop after bounded 3-attempt schedule")

        // 3. Teardown cancels pending retry before attempt 2 fires (generous 400ms delay avoids CI jitter).
        attempts = 0
        rt.wakeClockSyncDelaysForTesting = [.zero, .milliseconds(400), .milliseconds(400)]
        rt.guestClockSyncAttemptForTesting = {
            attempts += 1
            return false
        }
        rt.handleHostWake()
        let reachedFirst = await waitUntil { attempts == 1 }
        XCTAssertTrue(reachedFirst)
        rt.teardown(error: nil)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(attempts, 1, "teardown must cancel pending wake clock sync retries")

        // 4. Stopped account does not attempt clock sync on wake.
        rt.handleHostWake()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(attempts, 1)
    }

    /// M-38b: Same-network Mac wake triggers path/exit-IP recheck on running fixed-node accounts after
    /// the settle delay (catching exit-IP drift or dead proxies), cancels pending wake rechecks if host
    /// invalidation fires during the settle window, and skips ineligible accounts.
    func testSameNetworkWakeTriggersFixedNodeRecheckAndRespectsGuards() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp/cch-wake-model-\(UUID().uuidString.prefix(8))")
        tempRoots.append(root)
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()

        func addAccount(_ rawID: String, mode: NetworkMode) throws -> AccountID {
            let id = try XCTUnwrap(AccountID(rawID))
            let proxy: AccountConfig.Proxy? = mode == .fixedNode
                ? .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                        keychainRef: AccountConfig.keychainRef(for: id))
                : nil
            let cfg = AccountConfig(
                id: id, displayName: rawID, macAddress: "02:00:00:00:00:22",
                cpus: 2, memoryMiB: 2048, network: mode, proxy: proxy,
                lastProbe: mode == .fixedNode
                    ? .init(ip: "203.0.113.10", location: "Tokyo, JP", isp: "ExampleISP", latencyMs: 50, checkedAt: Date())
                    : nil,
                machineIdB64: VZGenericMachineIdentifier().dataRepresentation.base64EncodedString()
            )
            try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
            try store.save(cfg)
            if mode == .fixedNode {
                try store.secrets.save(ProxySecret(exit: "socks5://192.0.2.10:1080"), for: id)
            }
            return id
        }

        let liveID = try addAccount("fixed-live", mode: .fixedNode)
        let settleCancelID = try addAccount("fixed-settle-cancel", mode: .fixedNode)
        let outageID = try addAccount("fixed-outage", mode: .fixedNode)
        let heldID = try addAccount("fixed-held", mode: .fixedNode)
        let directID = try addAccount("host-direct", mode: .hostDirect)

        let model = try AppModel(paths: paths, secrets: store.secrets)
        defer {
            model.runtimes.forEach { $0.teardown(error: nil) }
            model.shutdownControl()
        }

        let liveRT = try XCTUnwrap(model.runtime(liveID))
        let settleCancelRT = try XCTUnwrap(model.runtime(settleCancelID))
        let outageRT = try XCTUnwrap(model.runtime(outageID))
        let heldRT = try XCTUnwrap(model.runtime(heldID))
        let directRT = try XCTUnwrap(model.runtime(directID))

        let markerLog = root.appendingPathComponent("probe-invocations.log")
        let driftHelper = try writeFakeProbeHelper(in: root, script: """
        #!/bin/sh
        echo "probed" >> "\(markerLog.path)"
        echo '{"ok":true,"ip":"198.51.100.99","location":"Osaka, JP","isp":"ExampleISP","latency_ms":65}'
        """)

        let ep = UpstreamEndpoint(ipv4: "127.0.0.1", port: 1080, user: nil, pass: nil)
        var clockSyncIDs: Set<AccountID> = []

        for (rt, mode) in [
            (liveRT, NetworkMode.fixedNode),
            (settleCancelRT, .fixedNode),
            (outageRT, .fixedNode),
            (heldRT, .fixedNode),
            (directRT, .hostDirect),
        ] {
            let instance = rt.beginStartAttempt(mode: mode, bootLabel: nil, completion: nil)
            rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
            rt.wakeClockSyncDelaysForTesting = [.zero]
            rt.wakeRecheckDelayForTesting = rt.id == settleCancelID ? .milliseconds(300) : .milliseconds(20)
            rt.guestClockSyncAttemptForTesting = {
                clockSyncIDs.insert(rt.id)
                return true
            }
            if mode == .fixedNode {
                let gw = try rt.makeGateway(for: instance)
                rt.attachGatewayForTesting(gw)
                rt.setUpstreamForTesting(ep)
                rt.probeHelperOverrideForTesting = driftHelper
                rt.gatewayDidArm(4, generation: rt.hostRevocation.netGate.current)
                rt.gatewayStateChanged(.connected, epoch: 4, instance: instance)
            }
        }

        // Put outageRT into host outage and heldRT into user confirmation hold before wake.
        outageRT.hostNetworkInvalidated(.init(satisfied: false, interfaces: []))
        heldRT.requireExitConfirmation(expected: "203.0.113.10", observed: "198.51.100.50")
        let heldOriginalError = heldRT.lastError

        // Fire Mac wake handler across all accounts.
        model.handleSystemWake()

        // Host network switch arrives during settleCancelRT's settle window -> cancels its wake recheck.
        settleCancelRT.hostNetworkInvalidated(.init(satisfied: true, interfaces: ["en7"]))

        let settled = await waitUntil(timeout: .seconds(4)) {
            !liveRT.netConnected && liveRT.lastError?.contains("198.51.100.99") == true && clockSyncIDs.count == 5
        }
        XCTAssertTrue(settled)
        // Wait past settleCancelRT's 300 ms window to ensure its cancelled wake recheck never fires.
        try await Task.sleep(for: .milliseconds(350))

        XCTAssertEqual(clockSyncIDs, [liveID, settleCancelID, outageID, heldID, directID],
                       "Every running account must receive wake guest clock sync")
        XCTAssertFalse(liveRT.netConnected, "Same-network wake recheck must pause on exit IP drift")
        XCTAssertTrue(liveRT.pluginNetworkPaused)
        XCTAssertTrue(liveRT.lastError?.contains("198.51.100.99") == true, String(describing: liveRT.lastError))

        // Only liveRT should have invoked the probe helper (settleCancelRT, outageRT, heldRT, directRT skipped).
        let invocations = (try? String(contentsOf: markerLog, encoding: .utf8))?
            .split(separator: "\n").count ?? 0
        XCTAssertEqual(invocations, 1, "Only eligible live same-network fixed-node account should probe on wake")
        XCTAssertEqual(heldRT.lastError, heldOriginalError, "Held account must remain undisturbed")
        XCTAssertFalse(settleCancelRT.checking)
        XCTAssertFalse(outageRT.checking)
        XCTAssertFalse(directRT.checking)
    }
}

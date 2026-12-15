import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

/// Host-side timezone sync & anti-host-leak invariants (#453).
@MainActor
final class GeoTimeZoneHostTests: XCTestCase {
    private var root: URL!
    private var openFDs: [Int32] = []

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-geo-\(UUID().uuidString.prefix(8))")
    }

    override func tearDown() async throws {
        for fd in openFDs where fd >= 0 { close(fd) }
        openFDs.removeAll()
        try? FileManager.default.removeItem(at: root)
    }

    private func makeStore() throws -> AccountStore {
        let store = AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        try store.prepareDirectories()
        return store
    }

    private func makeConnectedRuntime(
        store: AccountStore,
        id rawID: String,
        network: NetworkMode,
        bootedMode: NetworkMode? = nil,
        lastProbe: AccountConfig.Probe? = nil,
        hostTimezone: @escaping () -> String = { "Asia/Shanghai" }
    ) throws -> (AccountRuntime, Int32) {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        openFDs.append(contentsOf: fds)
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        addTeardownBlock { writer.cancelAndDrain() }

        let id = try XCTUnwrap(AccountID(rawID))
        let proxy: AccountConfig.Proxy? = network == .fixedNode
            ? .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                    keychainRef: AccountConfig.keychainRef(for: id))
            : nil
        let rawConfig = AccountConfig(
            id: id,
            displayName: rawID,
            macAddress: "02:11:22:33:44:55",
            cpus: 2,
            memoryMiB: 3072,
            network: network,
            proxy: proxy,
            lastProbe: lastProbe,
            machineIdB64: "AAAA"
        )
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)
        let saved = try store.save(rawConfig)

        let rt = AccountRuntime(config: saved, store: store, guest: GuestChannel(writer: writer))
        rt.hostTimeZoneIdentifier = hostTimezone
        let instance = rt.beginStartAttempt(mode: bootedMode ?? network, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        return (rt, fds[1])
    }

    private func drainSyncGeoOps(_ rt: AccountRuntime, peerFD: Int32,
                                 file: StaticString = #filePath, line: UInt = #line) -> [String] {
        rt.guest.send(.ping)
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        var ready = pollfd(fd: peerFD, events: Int16(POLLIN), revents: 0)
        while !String(decoding: received, as: UTF8.self).contains(#""op":"ping""#) {
            guard poll(&ready, 1, 2000) == 1 else {
                XCTFail("guest channel sent nothing", file: file, line: line)
                return []
            }
            let n = read(peerFD, &buffer, buffer.count)
            guard n > 0 else {
                XCTFail("guest channel closed", file: file, line: line)
                return []
            }
            received.append(contentsOf: buffer.prefix(n))
        }
        return received.split(separator: UInt8(ascii: "\n")).compactMap { lineData in
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(lineData))) as? [String: Any],
                  obj["op"] as? String == "sync_geo",
                  let tz = obj["timezone"] as? String else { return nil }
            return tz
        }
    }

    func testFixedNodeOnConnectUsesPersistedOrEtcUTCAndNeverLeaksHostTimezone() throws {
        let store = try makeStore()
        var hostReadCount = 0
        let hostProvider = { () -> String in
            hostReadCount += 1
            return "Asia/Shanghai"
        }

        // Fixed node WITHOUT persisted timezone -> must send Etc/UTC, never host Asia/Shanghai.
        let (rtNoTZ, fdNoTZ) = try makeConnectedRuntime(
            store: store,
            id: "fixed-notz",
            network: .fixedNode,
            lastProbe: .init(ip: "203.0.113.10", location: "Tokyo, JP", isp: "ISP", latencyMs: 40, checkedAt: Date()),
            hostTimezone: hostProvider
        )
        defer { rtNoTZ.teardown(error: nil) }
        rtNoTZ.guest.onConnected?()
        XCTAssertEqual(drainSyncGeoOps(rtNoTZ, peerFD: fdNoTZ), ["Etc/UTC"])
        XCTAssertEqual(hostReadCount, 0, "fixed_node must never read macOS host timezone")

        // Fixed node WITH persisted timezone -> sends persisted exit timezone on boot/reconnect.
        let (rtWithTZ, fdWithTZ) = try makeConnectedRuntime(
            store: store,
            id: "fixed-tz",
            network: .fixedNode,
            lastProbe: .init(ip: "203.0.113.11", location: "Istanbul, TR", isp: "ISP", latencyMs: 50,
                             checkedAt: Date(), timezone: "Europe/Istanbul"),
            hostTimezone: hostProvider
        )
        defer { rtWithTZ.teardown(error: nil) }
        rtWithTZ.guest.onConnected?()
        XCTAssertEqual(drainSyncGeoOps(rtWithTZ, peerFD: fdWithTZ), ["Europe/Istanbul"])
        XCTAssertEqual(hostReadCount, 0)
    }

    func testFixedNodeMaintenanceOfflineBootStillNeverLeaksHostTimezone() throws {
        let store = try makeStore()
        var hostRead = false
        let (rt, fd) = try makeConnectedRuntime(
            store: store,
            id: "fixed-maint",
            network: .fixedNode,
            bootedMode: .offline,
            lastProbe: nil,
            hostTimezone: {
                hostRead = true
                return "Asia/Shanghai"
            }
        )
        defer { rt.teardown(error: nil) }
        rt.guest.onConnected?()
        XCTAssertEqual(drainSyncGeoOps(rt, peerFD: fd), ["Etc/UTC"])
        rt.handleHostTimeZoneChanged()
        XCTAssertEqual(drainSyncGeoOps(rt, peerFD: fd), [])
        XCTAssertFalse(hostRead, "fixed_node account under temporary offline maintenance must never leak host timezone")
    }

    func testRecordProbePersistsTimezoneHotSyncsAndPreservesPersistedOnMissingField() throws {
        let store = try makeStore()
        let initialProbe = AccountConfig.Probe(
            ip: "203.0.113.20", location: "Tokyo, JP", isp: "ISP", latencyMs: 80, checkedAt: Date()
        )
        let (rt, fd) = try makeConnectedRuntime(
            store: store,
            id: "fixed-probe",
            network: .fixedNode,
            lastProbe: initialProbe,
            hostTimezone: { "Asia/Shanghai" }
        )
        defer { rt.teardown(error: nil) }

        rt.guest.onConnected?()
        XCTAssertEqual(drainSyncGeoOps(rt, peerFD: fd), ["Etc/UTC"])

        // Fresh probe discovers Asia/Tokyo -> persists to config.json and hot-syncs sync_geo.
        let beforeGen = try store.load(rt.id).generation
        rt.recordProbe(.init(ip: "203.0.113.20", location: "Tokyo, JP", isp: "ISP", latencyMs: 65,
                             countryCode: "JP", timezone: "Asia/Tokyo"))
        XCTAssertEqual(drainSyncGeoOps(rt, peerFD: fd), ["Asia/Tokyo"])
        let persisted = try store.load(rt.id)
        XCTAssertEqual(persisted.generation, beforeGen + 1)
        XCTAssertEqual(persisted.lastProbe?.timezone, "Asia/Tokyo")

        // Subsequent recheck for the SAME IP omits timezone -> retains Asia/Tokyo, no disk churn, no Etc/UTC downgrade.
        rt.recordProbe(.init(ip: "203.0.113.20", location: "Tokyo, JP", isp: "ISP", latencyMs: 70))
        XCTAssertEqual(try store.load(rt.id).generation, beforeGen + 1)
        XCTAssertEqual(rt.resolvedGuestTimeZone(), "Asia/Tokyo")
        XCTAssertEqual(drainSyncGeoOps(rt, peerFD: fd), [])
    }

    func testHotNodeSwitchAndOfflineHotBindSyncNewTimezoneImmediately() throws {
        let store = try makeStore()
        var currentHostTZ = "Asia/Shanghai"
        let (rt, fd) = try makeConnectedRuntime(
            store: store,
            id: "offline-bind",
            network: .offline,
            lastProbe: nil,
            hostTimezone: { currentHostTZ }
        )
        defer { rt.teardown(error: nil) }

        // While offline, guest follows host timezone (Asia/Shanghai).
        rt.guest.onConnected?()
        XCTAssertEqual(drainSyncGeoOps(rt, peerFD: fd), ["Asia/Shanghai"])

        // Hot-bind offline -> fixed_node with Tokyo probe: guest immediately switches to Asia/Tokyo.
        let secret = ProxySecret(exit: "socks5://192.0.2.10:1080", front: nil)
        let node = try NodeURI.parse(secret.exit).get()
        try rt.applyNewNode(
            secret: secret,
            node: node,
            probe: .init(ip: "203.0.113.30", location: "Tokyo, JP", isp: "JP ISP", latencyMs: 40,
                         countryCode: "JP", timezone: "Asia/Tokyo")
        )
        XCTAssertEqual(drainSyncGeoOps(rt, peerFD: fd), ["Asia/Tokyo"])
        XCTAssertEqual(try store.load(rt.id).lastProbe?.timezone, "Asia/Tokyo")

        // Host timezone changes after binding -> fixed_node MUST ignore it completely!
        currentHostTZ = "Europe/Paris"
        rt.handleHostTimeZoneChanged()
        XCTAssertEqual(drainSyncGeoOps(rt, peerFD: fd), [])

        // Hot-switch fixed_node to a new node whose probe lacks timezone -> switches to Etc/UTC (NOT stale Tokyo, NOT host Paris).
        let secret2 = ProxySecret(exit: "socks5://192.0.2.20:1080", front: nil)
        let node2 = try NodeURI.parse(secret2.exit).get()
        try rt.applyNewNode(
            secret: secret2,
            node: node2,
            probe: .init(ip: "203.0.113.31", location: "Unknown", isp: "ISP2", latencyMs: 50,
                         countryCode: nil, timezone: nil)
        )
        XCTAssertEqual(drainSyncGeoOps(rt, peerFD: fd), ["Etc/UTC"])
    }

    func testSystemTimeZoneChangeHotSyncsHostDirectAndOfflineButNeverFixedNode() throws {
        let store = try makeStore()
        var currentHostTZ = "Asia/Shanghai"

        let (directRT, directFD) = try makeConnectedRuntime(
            store: store,
            id: "direct-tz",
            network: .hostDirect,
            hostTimezone: { currentHostTZ }
        )
        defer { directRT.teardown(error: nil) }

        let (offlineRT, offlineFD) = try makeConnectedRuntime(
            store: store,
            id: "offline-tz",
            network: .offline,
            hostTimezone: { currentHostTZ }
        )
        defer { offlineRT.teardown(error: nil) }

        let (fixedRT, fixedFD) = try makeConnectedRuntime(
            store: store,
            id: "fixed-iso",
            network: .fixedNode,
            lastProbe: .init(ip: "203.0.113.40", location: "New York, US", isp: "US ISP", latencyMs: 30,
                             checkedAt: Date(), timezone: "America/New_York"),
            hostTimezone: { currentHostTZ }
        )
        defer { fixedRT.teardown(error: nil) }

        directRT.guest.onConnected?()
        offlineRT.guest.onConnected?()
        fixedRT.guest.onConnected?()
        XCTAssertEqual(drainSyncGeoOps(directRT, peerFD: directFD), ["Asia/Shanghai"])
        XCTAssertEqual(drainSyncGeoOps(offlineRT, peerFD: offlineFD), ["Asia/Shanghai"])
        XCTAssertEqual(drainSyncGeoOps(fixedRT, peerFD: fixedFD), ["America/New_York"])

        // Simulate macOS host timezone change.
        currentHostTZ = "America/Los_Angeles"
        directRT.handleHostTimeZoneChanged()
        offlineRT.handleHostTimeZoneChanged()
        fixedRT.handleHostTimeZoneChanged()

        XCTAssertEqual(drainSyncGeoOps(directRT, peerFD: directFD), ["America/Los_Angeles"])
        XCTAssertEqual(drainSyncGeoOps(offlineRT, peerFD: offlineFD), ["America/Los_Angeles"])
        XCTAssertEqual(drainSyncGeoOps(fixedRT, peerFD: fixedFD), [],
                       "NSSystemTimeZoneDidChange must never touch fixed_node VMs")

        // Repeating with unchanged host timezone is a no-op.
        directRT.handleHostTimeZoneChanged()
        XCTAssertEqual(drainSyncGeoOps(directRT, peerFD: directFD), [])
    }

    func testAppModelObservesSystemTimeZoneNotification() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let directID = try XCTUnwrap(AccountID("direct-obs"))
        let fixedID = try XCTUnwrap(AccountID("fixed-obs"))
        try store.save(AccountConfig(
            id: directID, displayName: "Direct", macAddress: "02:11:22:33:44:60",
            cpus: 2, memoryMiB: 3072, network: .hostDirect, proxy: nil, machineIdB64: "AAAA"
        ))
        try store.save(AccountConfig(
            id: fixedID, displayName: "Fixed", macAddress: "02:11:22:33:44:61",
            cpus: 2, memoryMiB: 3072, network: .fixedNode,
            proxy: .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                         keychainRef: AccountConfig.keychainRef(for: fixedID)),
            lastProbe: .init(ip: "203.0.113.50", location: "Tokyo, JP", isp: "ISP", latencyMs: 30,
                             checkedAt: Date(), timezone: "Asia/Tokyo"),
            machineIdB64: "AAAA"
        ))

        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        addTeardownBlock { @MainActor in model.shutdownControl() }

        let directRT = try XCTUnwrap(model.runtime(directID))
        let fixedRT = try XCTUnwrap(model.runtime(fixedID))

        var fdsDirect: [Int32] = [-1, -1]
        var fdsFixed: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fdsDirect), 0)
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fdsFixed), 0)
        openFDs.append(contentsOf: fdsDirect)
        openFDs.append(contentsOf: fdsFixed)

        let wDirect = SerialFDWriter(fd: fdsDirect[0], generation: 1)
        let wFixed = SerialFDWriter(fd: fdsFixed[0], generation: 1)
        addTeardownBlock { wDirect.cancelAndDrain(); wFixed.cancelAndDrain() }

        directRT.guest.adopt(writer: wDirect)
        fixedRT.guest.adopt(writer: wFixed)
        var hostTZ = "Europe/London"
        directRT.hostTimeZoneIdentifier = { hostTZ }
        fixedRT.hostTimeZoneIdentifier = { hostTZ }

        let dInst = directRT.beginStartAttempt(mode: .hostDirect, bootLabel: nil, completion: nil)
        directRT.didStartMachine(for: dInst, scheduleDeadline: { _ in }, connectGuest: {})
        defer { directRT.teardown(error: nil) }

        let fInst = fixedRT.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        fixedRT.didStartMachine(for: fInst, scheduleDeadline: { _ in }, connectGuest: {})
        defer { fixedRT.teardown(error: nil) }

        directRT.guest.onConnected?()
        fixedRT.guest.onConnected?()
        XCTAssertEqual(drainSyncGeoOps(directRT, peerFD: fdsDirect[1]), ["Europe/London"])
        XCTAssertEqual(drainSyncGeoOps(fixedRT, peerFD: fdsFixed[1]), ["Asia/Tokyo"])

        // Post the real Foundation notification that macOS sends on system timezone changes.
        hostTZ = "Australia/Sydney"
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(drainSyncGeoOps(directRT, peerFD: fdsDirect[1]), ["Australia/Sydney"])
        XCTAssertEqual(drainSyncGeoOps(fixedRT, peerFD: fdsFixed[1]), [])
    }
}

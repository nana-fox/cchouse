import AppKit
import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class SameExitBulkPauseTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cch-bulkpause-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeFixedConfig(id: String, name: String, ip: String) -> AccountConfig {
        let accountID = AccountID(id)!
        return AccountConfig(
            id: accountID,
            displayName: name,
            macAddress: "02:11:22:33:44:55",
            cpus: 2,
            memoryMiB: 2048,
            network: .fixedNode,
            proxy: .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                         keychainRef: AccountConfig.keychainRef(for: accountID)),
            lastProbe: .init(ip: ip, location: "Tokyo, Japan", isp: "Example ISP",
                             latencyMs: 95, checkedAt: Date()),
            machineIdB64: "AAAA"
        )
    }

    private func makeOnline(_ rt: AccountRuntime) {
        let attempt = rt.beginStartAttempt(mode: rt.mode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        if rt.mode == .fixedNode {
            rt.setNetConnectedForTesting(true)
        }
    }

    private func makePaused(_ rt: AccountRuntime) {
        let attempt = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        rt.setNetConnectedForTesting(false)
    }

    func testFlaggingWithoutOtherOnlineSameExitEnvsFlagsImmediately() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let c1 = makeFixedConfig(id: "env1", name: "环境一", ip: "198.51.100.10")
        let c2 = makeFixedConfig(id: "env2", name: "环境二", ip: "198.51.100.10")
        let c3 = makeFixedConfig(id: "env3", name: "环境三", ip: "198.51.100.20")
        let c4 = AccountConfig(id: AccountID("env4")!, displayName: "离线环境", macAddress: "02:11:22:33:44:56",
                               cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        for cfg in [c1, c2, c3, c4] { try store.save(cfg) }

        let model = try AppModel(paths: paths, secrets: nil)
        defer { model.shutdownControl() }

        let rt1 = try XCTUnwrap(model.runtime(c1.id))
        let rt2 = try XCTUnwrap(model.runtime(c2.id))
        let rt3 = try XCTUnwrap(model.runtime(c3.id))
        let rt4 = try XCTUnwrap(model.runtime(c4.id))
        defer { [rt1, rt2, rt3, rt4].forEach { $0.teardown(error: nil) } }

        makeOnline(rt1)
        // rt2 shares IP but is stopped; rt3 is online with a different IP; rt4 is offline.
        makeOnline(rt3)
        makeOnline(rt4)

        XCTAssertTrue(model.networkPolicyCoordinator.otherOnlineFixedRuntimesSharingExitIP("198.51.100.10", excluding: rt1.id).isEmpty)

        model.requestFlagExitIP("198.51.100.10", reason: .kyc, from: rt1)
        XCTAssertNil(model.dialog, "no confirmation prompt when no other online environment shares the IP")
        let record = try XCTUnwrap(model.flaggedExitRecord(for: "198.51.100.10"))
        XCTAssertEqual(record.reason, .kyc)
        XCTAssertEqual(record.lastEnvName, "环境一")
        XCTAssertEqual(rt1.phase, .online)
        XCTAssertEqual(rt3.phase, .online)
    }

    func testFlaggingWithOtherOnlineSameExitEnvsPromptsAndBulkPausesAffectedOnly() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let sharedIP = "198.51.100.55"
        let sourceCfg = makeFixedConfig(id: "src", name: "源环境", ip: sharedIP)
        let peerACfg = makeFixedConfig(id: "peera", name: "同出口甲", ip: sharedIP)
        let peerBCfg = makeFixedConfig(id: "peerb", name: "同出口乙", ip: sharedIP)
        let pausedPeerCfg = makeFixedConfig(id: "paused", name: "已暂停同出口", ip: sharedIP)
        let stoppedPeerCfg = makeFixedConfig(id: "stopped", name: "已关机同出口", ip: sharedIP)
        let otherIPCfg = makeFixedConfig(id: "other", name: "不同出口", ip: "203.0.113.77")
        for cfg in [sourceCfg, peerACfg, peerBCfg, pausedPeerCfg, stoppedPeerCfg, otherIPCfg] {
            try store.save(cfg)
        }

        let model = try AppModel(paths: paths, secrets: nil)
        defer { model.shutdownControl() }

        let src = try XCTUnwrap(model.runtime(sourceCfg.id))
        let peerA = try XCTUnwrap(model.runtime(peerACfg.id))
        let peerB = try XCTUnwrap(model.runtime(peerBCfg.id))
        let pausedPeer = try XCTUnwrap(model.runtime(pausedPeerCfg.id))
        let stoppedPeer = try XCTUnwrap(model.runtime(stoppedPeerCfg.id))
        let otherIP = try XCTUnwrap(model.runtime(otherIPCfg.id))
        defer { [src, peerA, peerB, pausedPeer, stoppedPeer, otherIP].forEach { $0.teardown(error: nil) } }

        makeOnline(src)
        makeOnline(peerA)
        makeOnline(peerB)
        makePaused(pausedPeer)
        // stoppedPeer stays stopped
        makeOnline(otherIP)

        let detected = model.networkPolicyCoordinator.otherOnlineFixedRuntimesSharingExitIP(sharedIP, excluding: src.id)
        XCTAssertEqual(Set(detected.map(\.id)), Set([peerA.id, peerB.id]))

        model.requestFlagExitIP(sharedIP, reason: .banned, from: src)
        guard case .flagExitIP(let prompt)? = model.dialog else {
            return XCTFail("expected flagExitIP confirmation dialog")
        }
        XCTAssertEqual(prompt.ip, sharedIP)
        XCTAssertEqual(prompt.reason, .banned)
        XCTAssertEqual(Set(prompt.affectedIDs), Set([peerA.id, peerB.id]))
        XCTAssertTrue(prompt.message.contains("同出口甲"))
        XCTAssertTrue(prompt.message.contains("同出口乙"))
        XCTAssertTrue(prompt.message.contains(sharedIP))
        XCTAssertNil(model.flaggedExitRecord(for: sharedIP), "must not flag before confirmation")

        // Option 1: Flag only leaves peers online.
        let flagOnlyPaused = model.commitFlagExitIP(prompt, pauseAffected: false)
        XCTAssertEqual(flagOnlyPaused, 0)
        XCTAssertEqual(model.flaggedExitRecord(for: sharedIP)?.reason, .banned)
        XCTAssertEqual(peerA.phase, .online)
        XCTAssertEqual(peerB.phase, .online)

        // Reset flag and confirm Option 2: Flag AND pause affected peers.
        model.unflagExitIP(sharedIP)
        XCTAssertNil(model.flaggedExitRecord(for: sharedIP))

        let pausedCount = model.commitFlagExitIP(prompt, pauseAffected: true)
        XCTAssertEqual(pausedCount, 2)
        XCTAssertEqual(model.flaggedExitRecord(for: sharedIP)?.reason, .banned)
        XCTAssertEqual(peerA.phase, .pausedDisconnected)
        XCTAssertEqual(peerB.phase, .pausedDisconnected)
        XCTAssertFalse(peerA.netConnected)
        XCTAssertFalse(peerB.netConnected)
        XCTAssertNil(peerA.networkRetrySecret(userInitiated: false), "holdForUser must block auto-reconnect")
        XCTAssertNil(peerB.networkRetrySecret(userInitiated: false), "holdForUser must block auto-reconnect")
        XCTAssertTrue(peerA.networkError?.contains("已封禁") == true)
        XCTAssertEqual(otherIP.phase, .online, "unrelated exit IP must stay online")
        XCTAssertEqual(stoppedPeer.phase, .stopped)
    }

    func testFlaggedExitPersistsIntoNodeWizardAfterOriginatingEnvRemoved() throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let cfg = makeFixedConfig(id: "temp1", name: "临时环境", ip: "198.51.100.88")
        try store.save(cfg)

        do {
            let model = try AppModel(paths: paths, secrets: nil)
            defer { model.shutdownControl() }

            let rt = try XCTUnwrap(model.runtime(cfg.id))
            model.requestFlagExitIP("198.51.100.88", reason: .kyc, from: rt)
            XCTAssertEqual(model.flaggedExitRecord(for: "198.51.100.88")?.reason, .kyc)
        }

        // Remove the environment directory on disk and reload a fresh AppModel.
        try FileManager.default.removeItem(at: paths.accountDir(cfg.id))

        let reopened = try AppModel(paths: paths, secrets: nil)
        defer { reopened.shutdownControl() }
        XCTAssertTrue(reopened.runtimes.isEmpty)
        XCTAssertEqual(reopened.flaggedExitRecord(for: "198.51.100.88")?.reason, .kyc)

        let wizard = NodeWizard(
            model: reopened,
            kind: .new,
            prefill: "socks5://192.0.2.10:1080",
            result: .init(ip: "198.51.100.88", location: "Hong Kong", isp: "Vultr Holdings, LLC",
                          latencyMs: 120, countryCode: "HK")
        )
        wizard.phase = .passed
        XCTAssertEqual(wizard.spec.exitRisks?.map(\.kind), [.flaggedIP, .unsupportedRegion, .datacenterISP])
        XCTAssertEqual(wizard.spec.applyTitle, "创建", "advisories remain warning-only and never hard-block")
    }

    func testFlaggedNodeCardAndNodeSheetFitCleanlyInLightAndDarkMode() throws {
        _ = NSApplication.shared
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let cfg = makeFixedConfig(id: "card1", name: "风控测试", ip: "198.51.100.66")
        try store.save(cfg)

        let model = try AppModel(paths: paths, secrets: nil)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.runtime(cfg.id))
        model.requestFlagExitIP("198.51.100.66", reason: .banned, from: rt)

        for dark in [false, true] {
            for compact in [true, false] {
                let width: CGFloat = compact ? 410 : 620
                let host = NSHostingView(rootView: NodeCard(rt: rt, compact: compact)
                    .frame(width: width)
                    .environmentObject(model)
                    .environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.layoutSubtreeIfNeeded()
                let size = host.fittingSize
                XCTAssertLessThanOrEqual(size.width, width + 1)
                XCTAssertLessThan(size.height, 280)
            }

            let wizard = NodeWizard(
                model: model,
                kind: .new,
                prefill: "socks5://192.0.2.10:1080",
                result: .init(ip: "198.51.100.66", location: "Hong Kong", isp: "DigitalOcean, LLC",
                              latencyMs: 140, countryCode: "HK")
            )
            wizard.phase = .passed
            wizard.steps = [.ok("140ms"), .ok("Hong Kong"), .ok("正常")]
            let sheetHost = NSHostingView(rootView: NodeSheet(wizard: wizard)
                .environmentObject(model)
                .environment(\.colorScheme, dark ? .dark : .light))
            sheetHost.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            sheetHost.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(sheetHost.fittingSize.height, SheetLayout.maxHeight)
        }
    }
}

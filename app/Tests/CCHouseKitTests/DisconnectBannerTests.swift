import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class DisconnectBannerTests: XCTestCase {
    func testEscalationAndRecovery() {
        let now = ContinuousClock.now
        var display = NetworkNoticeState()
        display.begin(at: now)
        display.begin(at: now + .seconds(38))
        XCTAssertEqual(display.notice(at: now + .seconds(59)), .reconnecting)
        XCTAssertEqual(display.notice(at: now + .seconds(60)), .failed)
        XCTAssertEqual(NetworkNotice.reconnecting.title, "正在重连…")
        XCTAssertEqual(NetworkNotice.reconnecting.subtitle, "已暂停联网，连上后自动恢复")
        XCTAssertEqual(NetworkNotice.failed.subtitle, "已暂停联网，可换线路或稍后再试")
        display = .init()
        display.begin(at: now + .seconds(62))
        XCTAssertEqual(display.notice(at: now + .seconds(63)), .reconnecting)
    }

    func testActionableProblemsSkipDelay() {
        let now = ContinuousClock.now
        for reason in [NetworkNotice.authentication, .dns, .settings, .missingComponent,
                       .changed("192.0.2.1", "192.0.2.2"), .flagged("192.0.2.2", "已封禁")] {
            var display = NetworkNoticeState()
            display.begin(at: now)
            display.problem = reason
            XCTAssertEqual(display.notice(at: now), reason)
            XCTAssertTrue(reason.subtitle.contains(AccountPhase.pausedDisconnected.label))
        }
        XCTAssertEqual(NetworkNotice.changed("192.0.2.1", "192.0.2.2").retryTitle, "确认并重连")
    }

    private func fixture() throws -> (AppModel, AccountRuntime) {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-banner-\(UUID().uuidString.prefix(8))")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let id = AccountID("bn01")!
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        var config = AccountConfig(id: id, displayName: "测试账号", macAddress: "02:11:22:33:44:55",
                                   cpus: 2, memoryMiB: 2048, network: .fixedNode, proxy: nil,
                                   createdAt: Date(), machineIdB64: "AAAA")
        config.proxy = .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                             keychainRef: AccountConfig.keychainRef(for: id))
        try store.save(config)
        let model = try AppModel(paths: paths, secrets: nil)
        let rt = try XCTUnwrap(model.runtime(id))
        rt.applyUIPreviewState(mode: .fixedNode, claude: nil)
        rt.netGate.open()
        return (model, rt)
    }

    func testRetryRefusalKeepsExitDecisionAndExplainsWhatToDo() throws {
        for changed in [true, false] {
            let (model, rt) = try fixture()
            defer { model.shutdownControl() }
            if changed {
                rt.requireExitConfirmation(expected: "192.0.2.1", observed: "192.0.2.2")
            } else {
                XCTAssertTrue(rt.pauseNetworkForFlaggedExit(ip: "192.0.2.2", reason: .banned))
            }
            let notice = rt.networkNotice()
            XCTAssertEqual(notice.retryTitle, changed ? "确认并重连" : "仍要重连")
            func check(_ message: String) {
                model.retryNetwork(rt, for: notice)
                XCTAssertEqual(model.toast?.message, message)
                XCTAssertEqual(rt.networkNotice(), notice)
                XCTAssertTrue(rt.holdForUser)
                XCTAssertFalse(rt.netConnected)
            }
            rt.pendingHostPath = .init(satisfied: false, interfaces: [])
            check("这台 Mac 尚未联网，请稍后重试。")
            rt.pendingHostPath = nil
            check("没有找到网络信息，请重新设置网络。")
            try Data().write(to: rt.paths.accountDir(rt.id).appendingPathComponent(".fixed-node-binding.json"))
            check("网络更换尚未完成，请稍后重试。")
        }
    }

    func testHostOfflineTimeDoesNotCountAsFailedNodeRetries() throws {
        let (model, rt) = try fixture()
        defer { model.shutdownControl() }
        rt.hostNetworkInvalidated(.init(satisfied: false, interfaces: []))
        XCTAssertNil(rt.noticeState.deadline)
        XCTAssertEqual(rt.networkNotice(), .hostOffline)
        rt.hostNetworkRestored(.init(satisfied: true, interfaces: []))
        XCTAssertEqual(rt.networkNotice(at: .now + .seconds(120)), .reconnecting)
    }

    func testNarrowWidthKeepsSingleLineWithoutClippingButtons() throws {
        let (model, rt) = try fixture()
        defer { model.shutdownControl() }
        rt.netConnected = false
        func height(_ notice: NetworkNotice) -> CGFloat {
            let view = NetworkNoticeContent(rt: rt, notice: notice, inCard: false)
            let host = NSHostingView(rootView: view.frame(width: 630).environmentObject(model))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let baseline = height(.failed)
        XCTAssertGreaterThan(baseline, 20)
        rt.networkError = String(repeating: "TLS/REALITY 握手失败", count: 100)
        for notice in [NetworkNotice.failed, .reconnecting, .connecting, .wake,
                       .changed("198.51.100.222", "198.51.100.233")] {
            XCTAssertLessThanOrEqual(height(notice), baseline + 2)
        }
        XCTAssertNil(WorkspaceBanner.pick(for: rt, networkInCard: true))
        XCTAssertEqual(WorkspaceBanner.pick(for: rt, hostSpace: "low", networkInCard: true), .hostSpace("low"))
        XCTAssertEqual(WorkspaceBanner.pick(for: rt, baseNeedsSetup: true, networkInCard: true), .baseSetup)
        rt.lastError = "error"
        XCTAssertEqual(WorkspaceBanner.pick(for: rt, networkInCard: true), .error("error"))
        rt.pendingHostPath = .init(satisfied: false, interfaces: [])
        XCTAssertEqual(rt.networkNotice(), .hostOffline)
        rt.pendingHostPath = nil
        rt.netConnected = true
        XCTAssertNil(rt.noticeState.deadline)
        rt.requireExitConfirmation(expected: "192.0.2.1", observed: "192.0.2.2")
        XCTAssertEqual(rt.networkNotice(), .changed("192.0.2.1", "192.0.2.2"))
        rt.markNodeReplaced()
        XCTAssertNil(rt.noticeState.problem)
    }
}

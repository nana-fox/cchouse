import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class DisconnectBannerTests: XCTestCase {
    func testInlineReasonFormatting() {
        XCTAssertNil(DisconnectBanner.inlineReason(from: nil))
        XCTAssertNil(DisconnectBanner.inlineReason(from: ""))
        XCTAssertNil(DisconnectBanner.inlineReason(from: "   \n\t  \r\n "))
        XCTAssertEqual(DisconnectBanner.inlineReason(from: "  TLS/REALITY 握手失败  "), "TLS/REALITY 握手失败")
        XCTAssertEqual(
            DisconnectBanner.inlineReason(from: "连接上游失败\n更多底层细节不应换行显示"),
            "连接上游失败"
        )
        XCTAssertEqual(
            DisconnectBanner.inlineReason(from: "\n  上游认证失败 \r\n第二行"),
            "上游认证失败"
        )
        XCTAssertEqual(
            DisconnectBanner.inlineReason(from: AccountRuntime.gatewayProbeFailure),
            "代理连接超时或无响应"
        )
        XCTAssertEqual(
            DisconnectBanner.inlineReason(from: "出口 IP 已变化（198.51.100.1 → 203.0.113.2），已暂停联网。确认无误后点「重试」。"),
            "出口 IP 已变化（198.51.100.1 → 203.0.113.2）"
        )
        XCTAssertNil(DisconnectBanner.inlineReason(from: "，已暂停联网。"))
    }

    func testDetailTextCombinesRetryAndReason() {
        XCTAssertEqual(DisconnectBanner.title, "网络已断开，已暂停联网")
        XCTAssertEqual(
            DisconnectBanner.detailText(reconnecting: false, retryCount: 0, lastError: nil),
            ""
        )
        XCTAssertEqual(
            DisconnectBanner.detailText(reconnecting: false, retryCount: 0, lastError: "   \n "),
            ""
        )
        XCTAssertEqual(
            DisconnectBanner.detailText(reconnecting: false, retryCount: 0, lastError: "TLS/REALITY 握手失败"),
            " · TLS/REALITY 握手失败"
        )
        XCTAssertEqual(
            DisconnectBanner.detailText(reconnecting: true, retryCount: 0, lastError: nil),
            ""
        )
        XCTAssertEqual(
            DisconnectBanner.detailText(reconnecting: true, retryCount: 0, lastError: "TLS/REALITY 握手失败"),
            " · TLS/REALITY 握手失败"
        )
        XCTAssertEqual(
            DisconnectBanner.detailText(reconnecting: true, retryCount: 3, lastError: nil),
            " · 重试中（3）"
        )
        XCTAssertEqual(
            DisconnectBanner.detailText(reconnecting: true, retryCount: 2, lastError: "连接上游失败\n详细堆栈"),
            " · 重试中（2） · 连接上游失败"
        )
        XCTAssertEqual(
            DisconnectBanner.detailText(reconnecting: true, retryCount: 2, lastError: AccountRuntime.gatewayProbeFailure),
            " · 重试中（2） · 代理连接超时或无响应"
        )
    }

    func testNarrowWidthKeepsSingleLineWithoutClippingButtons() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-banner-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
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
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.runtime(id))

        let baselineHost = NSHostingView(rootView: DisconnectBanner(rt: rt).frame(width: 460).environmentObject(model))
        baselineHost.layoutSubtreeIfNeeded()
        let baselineHeight = baselineHost.fittingSize.height

        rt.networkError = "TLS/REALITY 握手失败：无法验证上游服务器证书链，请检查网络配置或更换出口后重试。"

        let longErrorHost = NSHostingView(rootView: DisconnectBanner(rt: rt).frame(width: 460).environmentObject(model))
        longErrorHost.layoutSubtreeIfNeeded()
        let longErrorHeight = longErrorHost.fittingSize.height

        XCTAssertEqual(longErrorHeight, baselineHeight, accuracy: 2.0,
                       "Long lastError must truncate on a single line without wrapping the banner vertically")

        let wakeHost = NSHostingView(rootView: WakeVerifyingBanner().frame(width: 460))
        wakeHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(wakeHost.fittingSize.height, 20)
        XCTAssertLessThanOrEqual(wakeHost.fittingSize.height, baselineHeight + 4)

        let connectingHost = NSHostingView(rootView: ConnectingBanner(rt: rt).frame(width: 460).environmentObject(model))
        connectingHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(connectingHost.fittingSize.height, baselineHeight, accuracy: 2.0)
    }
}

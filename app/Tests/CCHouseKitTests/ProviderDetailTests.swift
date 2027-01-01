import AppKit
@testable import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class ProviderDetailTests: XCTestCase {
    private typealias Provider = GuestPluginProtocol.Management.Provider
    private let known = Provider(id: "a", name: "Claude Code", kind: .subscription,
                                 source: .discovered, enabled: true, modelCount: 0)
    private let configured = Provider(id: "b", name: "Anthropic", kind: .api,
                                      source: .configured, enabled: true, modelCount: 3)

    @MainActor
    private final class Fake {
        private enum WaitError: Error {
            case timedOut(expected: Int, received: Int, pending: Int)
        }

        var calls: [ProviderQuery] = []
        var pending: [CheckedContinuation<ProviderDirectory, Error>] = []
        func read(_ action: ProviderQuery) async throws -> ProviderDirectory {
            calls.append(action)
            return try await withCheckedThrowingContinuation { pending.append($0) }
        }
        func wait(_ count: Int) async throws {
            for _ in 0..<100 {
                if calls.count >= count, !pending.isEmpty { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw WaitError.timedOut(expected: count, received: calls.count, pending: pending.count)
        }
    }

    func testUpgradeEntryOnlyKnownEmptyBlocksNewConnections() async throws {
        let checkbox = PluginRowSpec.HostCheckbox(isOn: false)
        for state in ["empty", "available", "unknown"] {
            for complete in [true, false] {
                let json = #"{"id":"1","ok":true,"body":{"complete":\#(complete),"total":0,"revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","models":"\#(state)","providers":[]}}"#
                let answer = try GuestPluginProtocol.Management.decode(Data(json.utf8), id: "1")
                XCTAssertEqual(answer.models.rawValue, state)
                let display = ProviderDisplay(directory: answer)
                XCTAssertEqual(display.blocks(checkbox), complete && state == "empty")
                XCTAssertFalse(display.blocks(.init(isOn: true)))
            }
        }
        XCTAssertFalse(ProviderDisplay(loading: true).blocks(checkbox))
        XCTAssertFalse(ProviderDisplay(unsupported: true).blocks(checkbox))
        XCTAssertFalse(ProviderDisplay(notice: "刷新失败").blocks(checkbox))
        let model = ProviderDetailModel()
        defer { model.stop() }
        model.start { _ in throw ProviderReadError.environmentUnsupported }
        await model.waitUntilIdle()
        XCTAssertEqual(model.display.title, "请重启环境后再试")
        XCTAssertEqual(model.display.actionTitle, "重启")
        XCTAssertEqual(ProviderDisplay(unsupported: true).actionTitle, "检查更新…")
        let upgrade = ProviderDisplay(unsupported: true, updateAvailable: true)
        XCTAssertEqual(upgrade.title, "更新 Magpie 后可识别 Claude 订阅")
        XCTAssertEqual(upgrade.actionTitle, "更新…")
    }

    func testCompleteAndIncompleteResultsAndFailure() async throws {
        let fake = Fake()
        let data = ProviderDetailModel()
        defer { data.stop() }
        data.start(read: fake.read)
        XCTAssertEqual(data.display.subscriptionTitle, "正在识别 Claude 订阅…")
        try await fake.wait(1)
        fake.pending.removeFirst().resume(returning: .init(models: .unknown, complete: true, total: 0, providers: []))
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.subscriptionTitle, "未识别到 Claude 订阅")
        data.refresh()
        try await fake.wait(2)
        fake.pending.removeFirst().resume(returning: .init(models: .unknown, complete: false, total: 0, providers: []))
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.subscriptionTitle, "暂时无法识别")
        data.refresh()
        try await fake.wait(3)
        fake.pending.removeFirst().resume(returning: .init(models: .unknown, complete: false, total: 1, providers: [known]))
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.subscriptionTitle, "暂时无法识别")
        XCTAssertNil(data.display.notice)
        data.refresh()
        try await fake.wait(4)
        fake.pending.removeFirst().resume(throwing: ProviderReadError.unavailable)
        await data.waitUntilIdle()
        XCTAssertFalse(data.display.blocks(.init(isOn: false)))
        XCTAssertEqual(data.display.notice, "刷新失败")
        XCTAssertEqual(data.display.subscriptionTitle, "暂时无法识别")
        data.refresh()
        try await fake.wait(5)
        fake.pending.removeFirst().resume(returning: .init(models: .unknown, complete: true, total: 1, providers: [configured]))
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.notice, "已更新")
        XCTAssertEqual(data.display.subscriptionTitle, "未识别到 Claude 订阅")
    }

    func testPeriodicFailureKeepsOnlyConfirmedSubscriptionUntilRecoveryOrSourceChange() async throws {
        let fake = Fake()
        let model = ProviderDetailModel()
        defer { model.stop() }
        let positive = ProviderDirectory(models: .available, complete: true, total: 1, providers: [known])
        let apiOnly = ProviderDirectory(models: .available, complete: true, total: 1, providers: [configured])
        let visibility = Visibility()
        model.start(interval: .milliseconds(30), visible: { visibility.shown }, read: fake.read)
        try await fake.wait(1)
        fake.pending.removeFirst().resume(returning: positive)
        await model.waitUntilIdle()
        XCTAssertEqual(model.display.subscriptionTitle, "已识别 Claude 订阅")

        visibility.shown = true
        try await fake.wait(2)
        visibility.shown = false
        XCTAssertEqual(fake.calls, [.recheck, .inspect])
        fake.pending.removeFirst().resume(throwing: ProviderReadError.unavailable)
        await model.waitUntilIdle()
        XCTAssertEqual(model.display.directory, positive)
        XCTAssertEqual(model.display.subscriptionTitle, "上次已识别 Claude 订阅")
        XCTAssertEqual(model.display.notice, "刷新失败")
        XCTAssertTrue(model.display.canRefresh)

        model.refresh()
        try await fake.wait(3)
        fake.pending.removeFirst().resume(returning: apiOnly)
        await model.waitUntilIdle()
        XCTAssertEqual(model.display.subscriptionTitle, "未识别到 Claude 订阅")
        XCTAssertEqual(model.display.notice, "已更新")

        model.refresh()
        try await fake.wait(4)
        fake.pending.removeFirst().resume(returning: positive)
        await model.waitUntilIdle()
        model.refresh()
        try await fake.wait(5)
        fake.pending.removeFirst().resume(throwing: ProviderReadError.unavailable)
        await model.waitUntilIdle()
        XCTAssertEqual(model.display.subscriptionTitle, "上次已识别 Claude 订阅")
        model.start { _ in throw ProviderReadError.unavailable }
        XCTAssertNil(model.display.directory)
        await model.waitUntilIdle()
        XCTAssertEqual(model.display.subscriptionTitle, "暂时无法识别")
    }

    func testFailureAfterCompleteEmptyDoesNotLeaveAnEmptyConclusion() async throws {
        let fake = Fake()
        let data = ProviderDetailModel()
        defer { data.stop() }
        data.start(read: fake.read)
        try await fake.wait(1)
        let empty = ProviderDirectory(models: .empty, complete: true, total: 0, providers: [])
        fake.pending.removeFirst().resume(returning: empty)
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.subscriptionTitle, "未识别到 Claude 订阅")

        data.refresh()
        try await fake.wait(2)
        fake.pending.removeFirst().resume(throwing: ProviderReadError.unavailable)
        await data.waitUntilIdle()
        XCTAssertFalse(data.display.blocks(.init(isOn: false)))
        XCTAssertEqual(data.display.notice, "刷新失败")
        XCTAssertEqual(data.display.subscriptionTitle, "暂时无法识别")
        let deadline = ContinuousClock.now + .seconds(4)
        while data.display.notice != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(data.display.notice)
        XCTAssertEqual(data.display.subscriptionTitle, "暂时无法识别")
        XCTAssertTrue(data.display.canRefresh)

        data.refresh()
        try await fake.wait(3)
        fake.pending.removeFirst().resume(returning: empty)
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.subscriptionTitle, "未识别到 Claude 订阅")
    }

    func testReturningDuringDiscoveryRunsOneFreshCheckAndSuppressesOldResult() async throws {
        let fake = Fake()
        let data = ProviderDetailModel()
        defer { data.stop() }
        data.start(read: fake.read)
        try await fake.wait(1)
        for _ in 0..<10 { data.returned() }
        fake.pending.removeFirst().resume(returning: .init(models: .unknown, complete: true, total: 0, providers: []))
        try await fake.wait(2)
        XCTAssertNil(data.display.directory)
        fake.pending.removeFirst().resume(returning: .init(models: .unknown, complete: true, total: 1, providers: [known]))
        await data.waitUntilIdle()
        XCTAssertEqual(fake.calls, [.recheck, .recheck])
        XCTAssertEqual(data.display.subscriptionTitle, "已识别 Claude 订阅")
    }

    func testManualFeedbackSurvivesForegroundRecheck() async throws {
        let fake = Fake()
        let data = ProviderDetailModel()
        defer { data.stop() }
        data.start(read: fake.read)
        try await fake.wait(1)
        fake.pending.removeFirst().resume(returning: .init(models: .unknown, complete: true, total: 0, providers: []))
        await data.waitUntilIdle()
        data.refresh()
        data.returned()
        try await fake.wait(2)
        fake.pending.removeFirst().resume(throwing: ProviderReadError.unavailable)
        try await fake.wait(3)
        fake.pending.removeFirst().resume(returning: .init(models: .unknown, complete: true, total: 1, providers: [known]))
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.notice, "已更新")
    }

    private struct Card: View {
        @State private var identity = UUID()
        let seen: (UUID) -> Void
        var body: some View { Text("Magpie").onAppear { seen(identity) } }
    }

    func testChangingProviderAccessKeepsCardState() async throws {
        _ = NSApplication.shared
        var appearances = [UUID]()
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 560, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        defer { window.close() }
        func panel(_ key: Int?) -> some View {
            ProviderPanel(key: key, read: { _ in throw ProviderReadError.unsupported }) {
                Card { appearances.append($0) }
            }
        }
        let host = NSHostingView(rootView: panel(nil))
        window.contentView = host
        window.orderBack(nil)
        for key in [nil, 1, 2, nil, 3] {
            host.rootView = panel(key)
            try await Task.sleep(for: .milliseconds(55))
        }
        XCTAssertEqual(appearances.count, 1)
    }

    private final class Visibility { var shown = false }

    func testAppearForegroundLeaveAndReturn() async throws {
        _ = NSApplication.shared
        let fake = Fake()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 560, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        defer { window.close() }
        let visibility = Visibility()
        let host = NSHostingView(rootView: AnyView(ProviderPanel(key: 1, read: fake.read, visible: {
            visibility.shown
        }) { Text("Magpie") }))
        window.contentView = host
        window.orderBack(nil)
        try await fake.wait(1)
        fake.pending.removeFirst().resume(returning: .init(models: .unknown, complete: true, total: 0, providers: []))
        try await Task.sleep(for: .milliseconds(100))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(fake.calls.count, 1)
        visibility.shown = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        try await fake.wait(2)
        host.rootView = AnyView(EmptyView())
        try await Task.sleep(for: .milliseconds(100))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        fake.pending.removeFirst().resume(throwing: ProviderReadError.unavailable)
        host.rootView = AnyView(ProviderPanel(key: 1, read: fake.read) { Text("Magpie") })
        try await fake.wait(3)
        XCTAssertEqual(fake.calls, [.recheck, .recheck, .recheck])
        fake.pending.removeFirst().resume(returning: .init(models: .unknown, complete: true, total: 0, providers: []))
    }

    func testSingleFlightPeriodicReadReturnAndLateReply() async throws {
        let a = Fake(), b = Fake()
        let data = ProviderDetailModel()
        defer { data.stop() }
        data.start(interval: .milliseconds(80), read: a.read)
        for _ in 0..<32 { data.refresh() }
        try await a.wait(1)
        try await Task.sleep(for: .milliseconds(110))
        XCTAssertEqual(a.calls, [.recheck])
        a.pending.removeFirst().resume(returning: .init(models: .unknown, complete: true, total: 1, providers: [known]))
        try await a.wait(2)
        XCTAssertEqual(a.calls, [.recheck, .inspect])
        data.stop()
        data.start(read: b.read)
        try await b.wait(1)
        b.pending.removeFirst().resume(returning: .init(models: .unknown, complete: true, total: 1, providers: [configured]))
        await data.waitUntilIdle()
        a.pending.removeFirst().resume(returning: .init(models: .unknown, complete: true, total: 1, providers: [known]))
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(a.calls.count, 2)
        XCTAssertEqual(data.display.subscriptionTitle, "未识别到 Claude 订阅")
        data.start(read: a.read)
        XCTAssertNil(data.display.directory)
        try await a.wait(3)
        data.returned()
        a.pending.removeFirst().resume(throwing: ProviderReadError.unsupported)
        await data.waitUntilIdle()
        XCTAssertFalse(data.display.canRefresh)
        XCTAssertEqual(data.display.title, "此版本的 Magpie 无法识别 Claude 订阅")
        data.refresh()
        XCTAssertFalse(data.display.loading)
    }
}

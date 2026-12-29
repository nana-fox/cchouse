import AppKit
import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class ProviderDetailTests: XCTestCase {
    private let known = ProviderDirectory.Row(id: "a", name: "Claude Code", kind: .subscription, models: nil)
    private let configured = ProviderDirectory.Row(id: "b", name: "Anthropic", kind: .api, models: 3)

    private final class Fake {
        var calls: [ProviderQuery] = []
        var pending: [CheckedContinuation<ProviderDirectory, Error>] = []
        func read(_ action: ProviderQuery) async throws -> ProviderDirectory {
            calls.append(action)
            return try await withCheckedThrowingContinuation { pending.append($0) }
        }
        func wait(_ count: Int) async throws {
            for _ in 0..<100 {
                if calls.count >= count { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw ProviderReadError.unavailable
        }
    }

    func testUpgradeEntryOnlyKnownEmptyBlocksNewConnections() async throws {
        let checkbox = PluginRowSpec.HostCheckbox(isOn: false)
        for state in ["empty", "available", "unknown"] {
            for complete in [true, false] {
                let json = #"{"id":"1","ok":true,"body":{"complete":\#(complete),"total":0,"revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","models":"\#(state)","providers":[]}}"#
                let answer = try GuestPluginProtocol.Management.decode(Data(json.utf8), id: "1")
                XCTAssertEqual(answer.models.rawValue, state)
                let display = ProviderDisplay(directory: .init(complete: complete, rows: [], total: 0, models: answer.models))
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
        XCTAssertEqual(upgrade.title, "更新 Magpie 后可显示供应商")
        XCTAssertEqual(upgrade.actionTitle, "更新…")
    }

    func testCompleteAndIncompleteResultsAndFailure() async throws {
        let fake = Fake()
        let data = ProviderDetailModel()
        defer { data.stop() }
        data.start(read: fake.read)
        XCTAssertEqual(data.display.title, "正在检测供应商…")
        try await fake.wait(1)
        fake.pending.removeFirst().resume(returning: .init(complete: true, rows: [], total: 0))
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.title, "未识别到供应商")
        data.refresh()
        try await fake.wait(2)
        fake.pending.removeFirst().resume(returning: .init(complete: false, rows: [], total: 0))
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.title, "暂时无法读取供应商")
        data.refresh()
        try await fake.wait(3)
        fake.pending.removeFirst().resume(returning: .init(complete: false, rows: [known], total: 1))
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.rows, [known])
        XCTAssertEqual(data.display.feedback, "未能全部更新")
        XCTAssertEqual(known.detail, "订阅")
        XCTAssertEqual(configured.detail, "API · 3 个模型")
        data.refresh()
        try await fake.wait(4)
        fake.pending.removeFirst().resume(throwing: ProviderReadError.unavailable)
        await data.waitUntilIdle()
        XCTAssertFalse(data.display.blocks(.init(isOn: false)))
        XCTAssertEqual(data.display.feedback, "刷新失败")
        XCTAssertEqual(data.display.rows, [known])
        data.refresh()
        try await fake.wait(5)
        fake.pending.removeFirst().resume(returning: .init(complete: true, rows: [configured], total: 1))
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.feedback, "已更新")
        XCTAssertEqual(data.display.rows, [configured])
    }

    func testFailureAfterCompleteEmptyDoesNotLeaveAnEmptyConclusion() async throws {
        let fake = Fake()
        let data = ProviderDetailModel()
        defer { data.stop() }
        data.start(read: fake.read)
        try await fake.wait(1)
        let empty = ProviderDirectory(complete: true, rows: [], total: 0, models: .empty)
        fake.pending.removeFirst().resume(returning: empty)
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.title, "未识别到供应商")

        data.refresh()
        try await fake.wait(2)
        fake.pending.removeFirst().resume(throwing: ProviderReadError.unavailable)
        await data.waitUntilIdle()
        XCTAssertFalse(data.display.blocks(.init(isOn: false)))
        XCTAssertEqual(data.display.feedback, "刷新失败")
        XCTAssertEqual(data.display.title, "暂时无法读取供应商")
        let deadline = ContinuousClock.now + .seconds(4)
        while data.display.feedback != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(data.display.feedback)
        XCTAssertEqual(data.display.title, "暂时无法读取供应商")
        XCTAssertTrue(data.display.canRefresh)

        data.refresh()
        try await fake.wait(3)
        fake.pending.removeFirst().resume(returning: empty)
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.title, "未识别到供应商")
    }

    func testReturningDuringDiscoveryRunsOneFreshCheckAndSuppressesOldResult() async throws {
        let fake = Fake()
        let data = ProviderDetailModel()
        defer { data.stop() }
        data.start(read: fake.read)
        try await fake.wait(1)
        for _ in 0..<10 { data.returned() }
        fake.pending.removeFirst().resume(returning: .init(complete: true, rows: [], total: 0))
        try await fake.wait(2)
        XCTAssertNil(data.display.directory)
        fake.pending.removeFirst().resume(returning: .init(complete: true, rows: [known], total: 1))
        await data.waitUntilIdle()
        XCTAssertEqual(fake.calls, [.recheck, .recheck])
        XCTAssertEqual(data.display.rows, [known])
    }

    func testManualFeedbackSurvivesForegroundRecheck() async throws {
        let fake = Fake()
        let data = ProviderDetailModel()
        defer { data.stop() }
        data.start(read: fake.read)
        try await fake.wait(1)
        fake.pending.removeFirst().resume(returning: .init(complete: true, rows: [], total: 0))
        await data.waitUntilIdle()
        data.refresh()
        data.returned()
        try await fake.wait(2)
        fake.pending.removeFirst().resume(throwing: ProviderReadError.unavailable)
        try await fake.wait(3)
        fake.pending.removeFirst().resume(returning: .init(complete: true, rows: [known], total: 1))
        await data.waitUntilIdle()
        XCTAssertEqual(data.display.feedback, "已更新")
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
        fake.pending.removeFirst().resume(returning: .init(complete: true, rows: [], total: 0))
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
        fake.pending.removeFirst().resume(returning: .init(complete: true, rows: [], total: 0))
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
        a.pending.removeFirst().resume(returning: .init(complete: true, rows: [known], total: 1))
        try await a.wait(2)
        XCTAssertEqual(a.calls, [.recheck, .inspect])
        data.stop()
        data.start(read: b.read)
        try await b.wait(1)
        b.pending.removeFirst().resume(returning: .init(complete: true, rows: [configured], total: 1))
        await data.waitUntilIdle()
        a.pending.removeFirst().resume(returning: .init(complete: true, rows: [known], total: 1))
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(a.calls.count, 2)
        XCTAssertEqual(data.display.rows, [configured])
        data.start(read: a.read)
        XCTAssertTrue(data.display.rows.isEmpty)
        try await a.wait(3)
        data.returned()
        a.pending.removeFirst().resume(throwing: ProviderReadError.unsupported)
        await data.waitUntilIdle()
        XCTAssertFalse(data.display.canRefresh)
        XCTAssertEqual(data.display.title, "这个 Magpie 版本不能显示供应商")
        data.refresh()
        XCTAssertFalse(data.display.loading)
    }
}

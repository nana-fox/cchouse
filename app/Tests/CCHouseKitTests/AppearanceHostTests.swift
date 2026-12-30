import AppKit
import CCHCore
import Darwin
import SwiftUI
import XCTest
@testable import CCHouseKit

/// 外观明暗切换 (#288) on the host: preferences persist, the App's appearance reaches every account's
/// guest as a `color_scheme` op, and an older guestd that does not know the op changes nothing.
@MainActor
final class AppearanceHostTests: XCTestCase {
    private var root: URL!
    private var fds: [Int32] = [-1, -1]

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-appear-\(UUID().uuidString.prefix(8))")
    }

    override func tearDown() async throws {
        for fd in fds where fd >= 0 { close(fd) }
        try? FileManager.default.removeItem(at: root)
    }

    private func makeModel(account: AccountID? = nil) throws -> AppModel {
        let paths = CCHPaths(root: root)
        if let account {
            let store = AccountStore(paths: paths, secrets: MemorySecretStore())
            try store.prepareDirectories()
            try store.save(AccountConfig(id: account, displayName: "Fixture", macAddress: "02:11:22:33:44:55",
                                         cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA"))
        }
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        addTeardownBlock { @MainActor in model.shutdownControl() }
        return model
    }

    /// A runtime whose guest channel writes into a socketpair; `fds[1]` plays guestd.
    private func connectedRuntime(_ model: AppModel) throws -> AccountRuntime {
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        addTeardownBlock { writer.cancelAndDrain() }
        let config = AccountConfig(id: AccountID("appear")!, displayName: "Appearance", macAddress: "02:11:22:33:44:56",
                                   cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        return AccountRuntime(config: config, store: model.store, guest: GuestChannel(writer: writer))
    }

    /// Every NDJSON line guestd received up to the ping that marks the end of the FIFO.
    private func receivedLines(_ rt: AccountRuntime, appendPing: Bool = true,
                               file: StaticString = #filePath, line: UInt = #line) -> [[String: String]] {
        if appendPing { rt.guest.send(.ping) }
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        var ready = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
        while !String(decoding: received, as: UTF8.self).contains(#""op":"ping""#) {
            guard poll(&ready, 1, 2000) == 1 else { XCTFail("guest channel sent nothing", file: file, line: line); return [] }
            let n = read(fds[1], &buffer, buffer.count)
            guard n > 0 else { XCTFail("guest channel closed", file: file, line: line); return [] }
            received.append(contentsOf: buffer.prefix(n))
        }
        return received.split(separator: UInt8(ascii: "\n")).compactMap {
            ((try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any])?.mapValues { String(describing: $0) }
        }.filter { $0["op"] != "ping" }
    }

    func testPreferencesPersistAndReload() throws {
        let model = try makeModel()
        XCTAssertEqual(model.global.appearance, .system)
        XCTAssertEqual(model.global.terminalTheme, .followAppearance)
        model.setAppearance(.light)
        model.setTerminalTheme(.custom)
        XCTAssertEqual(model.global.terminalCustomColors, .initial, "自定义 starts from the current dark terminal")
        let paper = TerminalCustomColors(background: RGB(0xFBF7EE), foreground: RGB(0x2A2A2A))
        model.setTerminalCustomColors(paper)

        let reloaded = model.store.loadState()
        XCTAssertEqual(reloaded.appearance, .light)
        XCTAssertEqual(reloaded.terminalTheme, .custom)
        XCTAssertEqual(reloaded.terminalCustomColors, paper)
        XCTAssertEqual(model.terminalPalette(appearanceIsDark: true).background, RGB(0xFBF7EE))

        model.setTerminalTheme(.tokyoNight)
        XCTAssertEqual(model.store.loadState().terminalCustomColors, paper, "switching away keeps the custom colors")
        XCTAssertEqual(model.terminalPalette(appearanceIsDark: false), .tokyoNight)
    }

    func testTerminalFollowsTheWindowAppearanceByDefault() throws {
        let model = try makeModel()
        XCTAssertEqual(model.terminalPalette(appearanceIsDark: false), .light)
        XCTAssertEqual(model.terminalPalette(appearanceIsDark: true), .dark)
        model.setTerminalTheme(.alwaysDark)
        XCTAssertEqual(model.terminalPalette(appearanceIsDark: false), .dark)
    }

    func testHostAppearanceReachesEveryAccount() throws {
        let id = AccountID("fixture")!
        let model = try makeModel(account: id)
        let rt = try XCTUnwrap(model.runtime(id))
        model.hostAppearanceChanged(isDark: true)
        XCTAssertEqual(model.guestColorScheme, .dark)
        XCTAssertEqual(rt.colorScheme, .dark)
        model.hostAppearanceChanged(isDark: false)
        XCTAssertEqual(rt.colorScheme, .light)
    }

    func testAppAppearanceDrivesTheGuestScheme() throws {
        let app = NSApplication.shared
        let before = app.appearance
        defer { app.appearance = before }
        let model = try makeModel()
        model.setAppearance(.dark)
        model.startAppearanceSync(app)
        XCTAssertEqual(app.appearance?.name, .darkAqua)
        XCTAssertEqual(model.guestColorScheme, .dark, "the initial appearance is known before any VM starts")
        model.setAppearance(.light)
        XCTAssertEqual(app.appearance?.name, .aqua)
        XCTAssertTrue(spin { model.guestColorScheme == .light })
        model.setAppearance(.system)
        XCTAssertNil(app.appearance, "跟随系统 hands the choice back to macOS")
    }

    func testSchemeChangesAreSentOnceToAConnectedGuest() throws {
        let model = try makeModel()
        let rt = try connectedRuntime(model)
        rt.setColorScheme(.dark)
        rt.setColorScheme(.dark) // unchanged: nothing more on the wire
        rt.setColorScheme(.light)
        XCTAssertEqual(receivedLines(rt).map { "\($0["op"] ?? ""):\($0["scheme"] ?? "")" },
                       ["color_scheme:dark", "color_scheme:light"])
    }

    func testReconnectReplaysScaleAndCurrentSchemeBeforePing() throws {
        let rt = try connectedRuntime(makeModel())
        let instance = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        defer { rt.teardown(error: nil) }
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        rt.setColorScheme(.dark)
        _ = receivedLines(rt)
        for _ in 0..<2 {
            rt.guest.onConnected?()
            let updates = receivedLines(rt, appendPing: false).filter {
                $0["op"] == "display_scale" || $0["op"] == "color_scheme"
            }
            XCTAssertEqual(updates.map { $0["op"] }, ["display_scale", "color_scheme"])
            XCTAssertEqual(updates.first?["scale"], String(rt.displayScale))
            XCTAssertEqual(updates.last?["scheme"], "dark")
            rt.guest.onDisconnected?()
        }
    }

    func testFrameChangesDeferChecksDuringLiveResize() {
        let old = NSSize(width: 880, height: 600)
        let new = NSSize(width: 900, height: 600)
        XCTAssertFalse(GuestDisplayView.shouldCheckFrameChange(from: old, to: new, inLiveResize: true))
        XCTAssertFalse(GuestDisplayView.shouldCheckFrameChange(from: old, to: old, inLiveResize: false))
        XCTAssertTrue(GuestDisplayView.shouldCheckFrameChange(from: old, to: new, inLiveResize: false))
    }

    func testRepairUsesBackingPixelsOnlyWhenScanoutIsStale() {
        let small = CGSize(width: 880, height: 600)
        let large = CGSize(width: 1760, height: 1200)
        XCTAssertEqual(DisplayMetrics.repairSize(backing: large, current: small), large)
        XCTAssertEqual(DisplayMetrics.repairSize(backing: small, current: large), small)
        XCTAssertNil(DisplayMetrics.repairSize(backing: large, current: large))
        XCTAssertNil(DisplayMetrics.repairSize(backing: .zero, current: large))
    }

    func testRejectedScaleIsRetriedAndOnlySuccessDeduplicates() async throws {
        let rt = try connectedRuntime(makeModel())
        let instance = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        defer { rt.teardown(error: nil) }
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        rt.guest.onConnected?()
        let first = try XCTUnwrap(receivedLines(rt, appendPing: false).first { $0["op"] == "display_scale" })
        let id = try XCTUnwrap(first["id"])
        rt.guest.handle(Data(#"{"id":"\#(id)","ok":false,"error":"not ready"}"#.utf8))
        try await Task.sleep(for: .milliseconds(650))
        let retry = try XCTUnwrap(receivedLines(rt).first { $0["op"] == "display_scale" })
        XCTAssertEqual(retry["scale"], first["scale"])
        let second = try XCTUnwrap(retry["id"])
        rt.guest.handle(Data(#"{"id":"\#(second)","ok":true}"#.utf8))
        rt.screenChanged(NSScreen.main)
        XCTAssertFalse(receivedLines(rt).contains { $0["op"] == "display_scale" })
    }

    func testOldScaleReplyCannotSuppressReplayOnNewConnection() throws {
        let rt = try connectedRuntime(makeModel())
        let instance = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        defer { rt.teardown(error: nil) }
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        func connect() throws -> String {
            rt.guest.onConnected?()
            return try XCTUnwrap(receivedLines(rt, appendPing: false).first { $0["op"] == "display_scale" }?["id"])
        }
        let old = try connect()
        rt.guest.onDisconnected?()
        let current = try connect()
        rt.guest.handle(Data(#"{"id":"\#(current)","ok":false,"error":"busy"}"#.utf8))
        rt.guest.handle(Data(#"{"id":"\#(old)","ok":true}"#.utf8))
        rt.screenChanged(NSScreen.main)
        XCTAssertEqual(receivedLines(rt).filter { $0["op"] == "display_scale" }.count, 1)
    }

    func testWakeChecksDisplayEvenWithConfirmedScale() throws {
        let rt = try connectedRuntime(makeModel())
        let instance = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        defer { rt.teardown(error: nil) }
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        rt.guest.onConnected?()
        let first = receivedLines(rt, appendPing: false)
        let id = try XCTUnwrap(first.first { $0["op"] == "display_scale" }?["id"])
        rt.guest.handle(Data(#"{"id":"\#(id)","ok":true}"#.utf8))
        rt.handleHostWake()
        XCTAssertEqual(receivedLines(rt).filter { $0["op"] == "display_scale" }.count, 1)
    }

    func testAnOlderGuestdRejectingTheOpChangesNothing() throws {
        let model = try makeModel()
        let rt = try connectedRuntime(model)
        rt.setColorScheme(.dark)
        let sent = receivedLines(rt)
        XCTAssertEqual(sent.count, 1)
        let id = try XCTUnwrap(sent.first?["id"])
        // What guestd before #288 answers for any op it cannot parse.
        rt.guest.handle(Data(#"{"id":"\#(id)","ok":false,"error":"invalid operation or arguments"}"#.utf8))
        XCTAssertTrue(rt.guest.isConnected, "the connection stays up")
        XCTAssertEqual(rt.colorScheme, .dark)
        rt.setColorScheme(.light)
        XCTAssertEqual(receivedLines(rt).map { $0["scheme"] }, ["light"], "later changes are still sent")
    }

    func testDisconnectedGuestQueuesNothing() throws {
        let model = try makeModel()
        let config = AccountConfig(id: AccountID("idle")!, displayName: "Idle", macAddress: "02:11:22:33:44:57",
                                   cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        let rt = AccountRuntime(config: config, store: model.store)
        XCTAssertFalse(rt.guest.isConnected)
        rt.setColorScheme(.dark)
        XCTAssertEqual(rt.colorScheme, .dark, "remembered and sent when guestd connects")
    }

    func testTerminalChromeInvertsOverlaysOnLightCanvases() {
        XCTAssertEqual(TerminalChrome(palette: .dark).colorScheme, .dark)
        XCTAssertEqual(TerminalChrome(palette: .light).colorScheme, .light)
        XCTAssertEqual(TerminalChrome(palette: .solarizedLight).overlay, .black)
        XCTAssertEqual(TerminalChrome(palette: .tokyoNight).overlay, .white)
        XCTAssertEqual(RGB(RGB(0x13161D).nsColor), RGB(0x13161D))
        XCTAssertEqual(RGB(NSColor(displayP3Red: 1, green: 0, blue: 0, alpha: 1)).red, 255, "wide-gamut picks clamp into sRGB")
    }

    private func spin(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return condition()
    }
}

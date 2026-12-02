import AppKit
import XCTest
@testable import CCHouseKit

/// v0.1.3: issue #3 (save panel swallowed under an open sheet).
@MainActor
final class V013HostTests: XCTestCase {
    private func window() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
    }

    /// 偏好设置 / 新建账号 are SwiftUI sheets on the main window: a panel must go on the frontmost sheet.
    func testPanelHostIsTheFrontmostSheet() {
        _ = NSApplication.shared
        let main = window(), sheet = window(), inner = window()
        XCTAssertNil(PanelPresenter.host(for: nil))
        XCTAssertTrue(PanelPresenter.host(for: main) === main)

        main.beginSheet(sheet)
        defer { main.endSheet(sheet) }
        XCTAssertTrue(main.attachedSheet === sheet, "fixture: the sheet is attached")
        XCTAssertTrue(PanelPresenter.host(for: main) === sheet)

        sheet.beginSheet(inner)
        defer { sheet.endSheet(inner) }
        XCTAssertTrue(PanelPresenter.host(for: main) === inner)
    }

    /// The real NSSavePanel actually comes up while another sheet is open (instead of queueing behind it).
    func testSavePanelShowsOverAnOpenSheet() {
        _ = NSApplication.shared
        let main = window(), sheet = window()
        main.beginSheet(sheet)
        defer { main.endSheet(sheet) }

        let panel = NSSavePanel()
        PanelPresenter.present(panel, over: main) { _ in }
        let shownOn = [main, sheet].first { $0.attachedSheet === panel }
        if let shownOn { shownOn.endSheet(panel) }
        XCTAssertTrue(shownOn === sheet, "save panel attached to \(String(describing: shownOn)), main.attachedSheet=\(String(describing: main.attachedSheet))")
    }

    // MARK: .starting race (v0.1.2 blind-review P0)

    /// AccountRuntime's lifecycle as a replayable model: the same transitions `start`, `stop`, the start
    /// callback, the graceful-stop timer and 升级环境 (stop, then start a new machine) drive, through the
    /// production reducers `beginStopping` / `settleStart`. Machines are numbered.
    private struct Lifecycle {
        typealias State = AccountRuntime.VMState
        var state = State.stopped
        var current: Int?
        var nextMachine = 0
        /// Machines whose `machine.start` has not called back yet (it may still succeed or fail).
        var starting: Set<Int> = []
        /// Machines asked to shut down gracefully, waiting for the 12 s timer / guest power-off.
        var shuttingDown: Set<Int> = []
        /// Real VMs that exist (started and not yet stopped).
        var alive: Set<Int> = []
        /// Machines a stop was requested for while they were current.
        var stopRequested: Set<Int> = []
        var restartAfterStop = false
        var stopsLeft = 2, upgradesLeft = 1
        var trace: [String] = []

        mutating func start() {
            guard state == .stopped else { return }
            let m = nextMachine
            nextMachine += 1
            current = m
            state = .starting
            starting.insert(m)
            trace.append("start(m\(m))")
        }

        mutating func stop() {
            guard state != .stopping, let m = current else { return }
            var next = state
            guard let d = AccountRuntime.beginStopping(&next) else { return }
            state = next
            stopRequested.insert(m)
            if d == .requestGraceful { shuttingDown.insert(m) }
        }

        mutating func startFinished(_ m: Int, ok: Bool) -> String? {
            guard starting.remove(m) != nil else { return nil }
            let before = state
            var s = state
            let action = AccountRuntime.settleStart(&s, isCurrent: current == m, succeeded: ok)
            if current != m, s != before { return "a finished old machine m\(m) changed the state" }
            if ok { alive.insert(m) }
            switch action {
            case .run: state = s
            case .finishStop: alive.remove(m); teardown()
            case .startFailed: teardown()
            case .stopDetached: alive.remove(m)
            case .discard: break
            }
            return nil
        }

        mutating func shutdownDone(_ m: Int) {
            guard shuttingDown.remove(m) != nil, current == m, state == .stopping else { return }
            alive.remove(m)
            teardown()
        }

        mutating func teardown() {
            state = .stopped
            current = nil
            if restartAfterStop { restartAfterStop = false; start() }
        }

        /// Every event that can happen next.
        var events: [(String, (inout Lifecycle) -> String?)] {
            var out: [(String, (inout Lifecycle) -> String?)] = []
            for m in starting.sorted() {
                out.append(("started(m\(m))", { $0.startFinished(m, ok: true) }))
                out.append(("startFailed(m\(m))", { $0.startFinished(m, ok: false) }))
            }
            for m in shuttingDown.sorted() { out.append(("shutdownDone(m\(m))", { $0.shutdownDone(m); return nil })) }
            if stopsLeft > 0, current != nil {
                out.append(("stop", { $0.stopsLeft -= 1; $0.stop(); return nil }))
            }
            if upgradesLeft > 0, current != nil, state != .stopping {
                out.append(("upgrade", { $0.upgradesLeft -= 1; $0.restartAfterStop = true; $0.stop(); return nil }))
            }
            return out
        }

        func violation() -> String? {
            if state == .running, let m = current, stopRequested.contains(m) {
                return "m\(m) bounced back to .running after a stop was requested"
            }
            if state == .running, current == nil { return ".running without a machine" }
            return nil
        }

        func quiescentViolation() -> String? {
            switch state {
            case .running: return alive == [current!] ? nil : "leaked VMs \(alive.subtracting([current!]))"
            case .stopped: return alive.isEmpty ? nil : "leaked VMs \(alive) after stop"
            case .starting, .stopping: return "stuck in \(state)"
            }
        }
    }

    /// Every interleaving of start completion (success / failure), a user stop, an upgrade restart and the
    /// graceful shutdown: no machine is ever published `.running` after a stop was requested for it, an old
    /// machine finishing late never touches the new one's state, and no VM is left running behind.
    func testStartingRaceAllInterleavings() {
        var explored: Set<String> = []
        var failures: [String] = []
        func explore(_ l: Lifecycle) {
            let events = l.events
            if events.isEmpty {
                explored.insert(l.trace.joined(separator: " → "))
                if let v = l.quiescentViolation() { failures.append("\(v): \(l.trace.joined(separator: " → "))") }
                return
            }
            for (name, apply) in events {
                var next = l
                next.trace.append(name)
                if let v = apply(&next) ?? next.violation() {
                    failures.append("\(v): \(next.trace.joined(separator: " → "))")
                    continue
                }
                explore(next)
            }
        }
        var l = Lifecycle()
        l.start()
        explore(l)
        print("starting race: \(explored.count) complete interleavings")
        XCTAssertGreaterThanOrEqual(explored.count, 40)
        // The orders that broke before v0.1.2 are among them: stop while starting, then the start succeeds;
        // 本机 → 固定节点 upgrade while starting, then a stop while the new machine is starting.
        for must in ["start(m0) → stop → started(m0)",
                     "start(m0) → upgrade → started(m0) → start(m1) → stop → started(m1)",
                     "start(m0) → upgrade → started(m0) → start(m1) → started(m1) → stop → shutdownDone(m1)"] {
            XCTAssertTrue(explored.contains { $0.hasPrefix(must) }, "not explored: \(must)")
        }
        XCTAssertEqual(failures.count, 0, failures.prefix(3).joined(separator: "\n"))
    }

    /// Every panel sheet goes through PanelPresenter (both 导出诊断包 entry points and 选择文件夹…).
    func testEveryPanelSheetGoesThroughPresenter() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit").standardizedFileURL
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertFalse(files.isEmpty)
        for f in files where f.lastPathComponent != "PanelPresenter.swift" {
            let text = try String(contentsOf: f, encoding: .utf8)
            XCTAssertFalse(text.contains("beginSheetModal(for:"), "\(f.lastPathComponent) presents a panel sheet directly")
        }
    }
}

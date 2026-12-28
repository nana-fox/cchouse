import AppKit
import CCHCore
import Darwin
import SwiftTerm
import XCTest
@testable import CCHouseKit

/// Host → guest clipboard pushes as ⌘V sees them, including across VM restarts.
@MainActor
final class HostClipboardPushTests: XCTestCase {
    func testPasteWaitsForAnUnansweredPushOfTheSamePasteboardState() throws {
        try withGuest { guest in
            guest.push() // focus push
            var pasted = 0
            guest.push { pasted += 1 } // ⌘V
            XCTAssertEqual(pasted, 0, "⌘V waits for the clipboard_set already on its way")
            try guest.reply(to: guest.singlePush(), ok: true)
            XCTAssertEqual(pasted, 1)

            guest.push { pasted += 1 }
            XCTAssertEqual(pasted, 2)
            XCTAssertTrue(try guest.drainPushes().isEmpty)
        }
    }

    func testFirstEligiblePasteOnNewVMResendsUnchangedText() throws {
        try withGuest { guest in
            guest.push()
            try guest.reply(to: guest.singlePush(), ok: true)
            guest.startNextVM()
            guest.model.noteUserGesture(guest.runtime)

            var pasted = 0
            guest.push { pasted += 1 }
            XCTAssertEqual(pasted, 0, "The old VM's success cannot satisfy the new VM's paste")
            try guest.reply(to: guest.singlePush(), ok: true)
            XCTAssertEqual(pasted, 1)
            guest.push()
            XCTAssertTrue(try guest.drainPushes().isEmpty)
        }
    }

    func testVMChangePreservesSuspensionAndBlockedPushesDoNotConsumeText() throws {
        try withGuest { guest in
            guest.model.showGuestBrowser(for: guest.runtime)
            guest.push()
            guest.startNextVM()
            guest.push()
            XCTAssertTrue(guest.model.clipboardPaused.contains(guest.runtime.id))
            guest.model.noteUserGesture(guest.runtime)
            var blocked = guest.context
            blocked.syncEnabled = false
            guest.push(context: blocked)
            blocked = guest.context
            blocked.isSelectedAccount = false
            guest.push(context: blocked)
            XCTAssertTrue(try guest.drainPushes().isEmpty)

            guest.push()
            try guest.reply(to: guest.singlePush(), ok: true)
        }
    }

    func testOldSuccessCannotReleaseNewPaste() throws {
        try checkLateReply(ok: true)
    }

    func testOldFailureCannotReleaseNewPasteOrInvalidateItsPush() throws {
        try checkLateReply(ok: false)
    }

    private func checkLateReply(ok: Bool) throws {
        try withGuest { guest in
            var oldPastes = 0
            guest.push { oldPastes += 1 }
            let old = try guest.singlePush()
            guest.startNextVM()
            var newPastes = 0
            guest.push { newPastes += 1 }
            guest.push { newPastes += 1 }
            XCTAssertEqual(newPastes, 0)

            try guest.reply(to: old, ok: ok)
            XCTAssertEqual(oldPastes, 1)
            XCTAssertEqual(newPastes, 0, "Only the new VM can release its waiters")
            let current = try guest.singlePush()
            guest.push()
            XCTAssertTrue(try guest.drainPushes().isEmpty, "An old failure must not clear the new delivery")
            try guest.reply(to: current, ok: true)
            XCTAssertEqual(newPastes, 2)
            guest.push()
            XCTAssertTrue(try guest.drainPushes().isEmpty)
        }
    }

    func testCurrentFailureAllowsRetryOfUnchangedText() throws {
        try withGuest { guest in
            guest.push()
            try guest.reply(to: guest.singlePush(), ok: false)
            guest.push()
            try guest.reply(to: guest.singlePush(), ok: true)
            guest.push()
            XCTAssertTrue(try guest.drainPushes().isEmpty)
        }
    }

    func testSwitchDoesNotForwardGuestCopyUntilPasteInEitherDirection() throws {
        try withGuest { first in
            let model = first.model
            model.hostHooks.isAppActive = { true }
            model.hostHooks.isMainWindowKey = { true }
            try withConnection(model: model, pasteboard: first.pasteboard, account: "other") { second in
                defer { second.runtime.teardown(error: nil) }
                model.tab = .browser
                for (source, destination) in [(first, second), (second, first)] {
                    model.selectedID = source.runtime.id
                    first.pasteboard.clearContents()
                    model.clipboardOAuthCoordinator.guestEvent(source.runtime, .clipboardChanged("fixture host text"))
                    XCTAssertEqual(first.pasteboard.string(forType: .string), "fixture host text")

                    model.selectedID = destination.runtime.id
                    model.pushHostClipboard(to: destination.runtime, beforePaste: nil)
                    model.noteUserGesture(destination.runtime)
                    model.pushHostClipboard(to: destination.runtime, beforePaste: nil)
                    guard try destination.drainPushes().isEmpty else {
                        return XCTFail("Switching or clicking forwarded the previous environment's text")
                    }

                    var pasted = false
                    model.pushHostClipboard(to: destination.runtime) { pasted = true }
                    XCTAssertFalse(pasted)
                    try destination.reply(to: destination.singlePush(), ok: true)
                    XCTAssertTrue(pasted)
                    model.pushHostClipboard(to: destination.runtime, beforePaste: nil)
                    XCTAssertTrue(try destination.drainPushes().isEmpty)

                    // Copying the same characters again on the Mac is a new pasteboard item.
                    first.pasteboard.clearContents()
                    XCTAssertTrue(first.pasteboard.setString("fixture host text", forType: .string))
                    model.pushHostClipboard(to: destination.runtime, beforePaste: nil)
                    try destination.reply(to: destination.singlePush(), ok: true)
                }
            }
        }
    }

    func testGuestMarkerSurvivesRestartAndGestureWithoutConsumingPaste() throws {
        try withGuest { guest in
            let model = guest.model
            model.hostHooks.isAppActive = { true }
            model.hostHooks.isMainWindowKey = { true }
            XCTAssertEqual(ClipboardOAuthCoordinator.writeGuestText("fixture host text", to: guest.pasteboard),
                           guest.pasteboard.changeCount)
            guest.startNextVM()
            model.showGuestBrowser(for: guest.runtime)
            model.noteUserGesture(guest.runtime)
            XCTAssertTrue(try guest.drainPushes().isEmpty)
            var completed = false
            guest.push { completed = true }
            XCTAssertFalse(completed)
            try guest.reply(to: guest.singlePush(), ok: true)
            XCTAssertTrue(completed)
        }
    }

    func testTerminalSelectionNeedsExplicitPasteAfterSwitch() throws {
        try withGuest { source in
            let view = source.runtime.terminal.view
            // Never run SwiftTerm's default copy against the user's general pasteboard.
            guard type(of: view) != TerminalView.self else {
                return XCTFail("Terminal selection bypasses the environment clipboard writer")
            }
            view.feed(text: "fixture host text")
            view.selectAll()
            let expected = try XCTUnwrap(view.getSelection())
            XCTAssertTrue(expected.contains("fixture host text"))
            source.pasteboard.clearContents()
            view.copy(self)
            XCTAssertEqual(source.pasteboard.string(forType: .string), expected)
            try withConnection(model: source.model, pasteboard: source.pasteboard, account: "other") { other in
                defer { other.runtime.teardown(error: nil) }
                other.push()
                XCTAssertTrue(try other.drainPushes().isEmpty)
                var pasted = false
                other.push { pasted = true }
                let frames = try other.drainPushes(expectedText: expected)
                XCTAssertEqual(frames.count, 1)
                try other.reply(to: XCTUnwrap(frames.first), ok: true)
                XCTAssertTrue(pasted)
            }
        }
    }

    /// Issue #585: right-click paste sends no key to the host, so the text must already be there.
    func testTerminalCopySyncsToItsOwnBrowserWithoutPasteKey() throws {
        try withGuest { guest in
            guest.copyInTerminal()
            guest.push()
            try guest.reply(to: guest.singlePush(), ok: true)
            guest.push()
            XCTAssertTrue(try guest.drainPushes().isEmpty)
            var pasted = false
            guest.push { pasted = true }
            XCTAssertTrue(pasted, "⌘V has nothing left to wait for")
            XCTAssertTrue(try guest.drainPushes().isEmpty)

            guest.copyInTerminal()
            guest.push()
            try guest.reply(to: guest.singlePush(), ok: true)
            guest.startNextVM()
            guest.push()
            try guest.reply(to: guest.singlePush(), ok: true)
        }
    }

    func testTerminalCopyReachesAnotherEnvironmentOnlyOnPaste() throws {
        try withGuest { source in
            source.copyInTerminal()
            try withConnection(model: source.model, pasteboard: source.pasteboard, account: "other") { other in
                defer { other.runtime.teardown(error: nil) }
                other.push()
                source.push()
                try source.reply(to: source.singlePush(), ok: true)
                other.push()
                XCTAssertTrue(try other.drainPushes().isEmpty)
                var pasted = false
                other.push { pasted = true }
                try other.reply(to: other.singlePush(), ok: true)
                XCTAssertTrue(pasted)

                source.copyInTerminal()
                other.push()
                XCTAssertTrue(try other.drainPushes().isEmpty, "One paste does not open automatic sync")
                source.pasteboard.clearContents()
                XCTAssertTrue(source.pasteboard.setString("fixture host text", forType: .string))
                other.push()
                try other.reply(to: other.singlePush(), ok: true)
            }
        }
    }

    func testTerminalCopyStaysSuspendedAfterProgrammaticFocus() throws {
        try withGuest { guest in
            guest.model.hostHooks.isAppActive = { true }
            guest.model.hostHooks.isMainWindowKey = { true }
            guest.copyInTerminal()
            guest.model.showGuestBrowser(for: guest.runtime)
            guest.push()
            XCTAssertTrue(try guest.drainPushes().isEmpty)
            guest.model.noteUserGesture(guest.runtime)
            try guest.reply(to: guest.singlePush(), ok: true)
        }
    }

    func testBrowserCopyIsNotEchoedAfterTerminalCopyOrVMRestart() throws {
        try withGuest { guest in
            guest.model.hostHooks.isAppActive = { true }
            guest.model.hostHooks.isMainWindowKey = { true }
            guest.model.tab = .browser
            guest.copyInTerminal()
            guest.model.clipboardOAuthCoordinator.guestEvent(guest.runtime, .clipboardChanged("fixture host text"))
            guest.push()
            guest.startNextVM()
            guest.push()
            XCTAssertTrue(try guest.drainPushes().isEmpty)
        }
    }

    /// The origin lives in memory only: another app process, or a recreated account with the same ID, cannot claim it.
    func testTerminalCopyOriginIsUnknownAfterAppRestartOrAccountRecreation() throws {
        try withGuest { guest in
            guest.copyInTerminal()
            try withConnection(model: guest.model, pasteboard: guest.pasteboard, account: "push") { recreated in
                defer { recreated.runtime.teardown(error: nil) }
                XCTAssertEqual(recreated.runtime.id, guest.runtime.id)
                try checkOnlyPasteForwards(recreated)
            }
            try withGuest(pasteboard: guest.pasteboard, checkOnlyPasteForwards)
        }
    }

    private func checkOnlyPasteForwards(_ guest: Guest) throws {
        guest.push()
        XCTAssertTrue(try guest.drainPushes().isEmpty)
        var pasted = false
        guest.push { pasted = true }
        try guest.reply(to: guest.singlePush(), ok: true)
        XCTAssertTrue(pasted)
    }

    func testTerminalCopyExposesNoEnvironmentIdentityOnPasteboard() throws {
        try withGuest { guest in
            guest.copyInTerminal()
            let items = try XCTUnwrap(guest.pasteboard.pasteboardItems)
            XCTAssertEqual(items.count, 1)
            let marker = NSPasteboard.PasteboardType("com.cchouse.guest-copy")
            XCTAssertEqual(Set(items[0].types), [.string, marker])
            XCTAssertEqual(items[0].data(forType: marker) ?? Data(), Data())
        }
    }

    func testAnotherAccountStartingDoesNotResetTheFirstAccountsDelivery() throws {
        try withGuest { first in
            first.push()
            try first.reply(to: first.singlePush(), ok: true)
            try withConnection(model: first.model, pasteboard: first.pasteboard, account: "other") { other in
                other.push()
                try other.reply(to: other.singlePush(), ok: true)
                other.runtime.teardown(error: nil)
            }
            first.push()
            XCTAssertTrue(try first.drainPushes().isEmpty)
        }
    }

    /// Issue #534: resuming from a programmatic pause via a user gesture immediately syncs host clipboard
    /// without waiting for the 0.5 s timer, while a gesture when already unpaused does not emit extra pushes.
    func testNoteUserGestureImmediatelySyncsOnlyWhenResumingFromPause() throws {
        try withGuest { guest in
            guest.model.hostHooks.isAppActive = { true }
            guest.model.hostHooks.isMainWindowKey = { true }

            guest.model.showGuestBrowser(for: guest.runtime)
            XCTAssertTrue(guest.model.clipboardPaused.contains(guest.runtime.id))
            XCTAssertTrue(try guest.drainPushes().isEmpty, "programmatic focus must not push clipboard")

            // Simulated mouseDown / user gesture resumes and immediately sends one clipboard_set.
            guest.model.noteUserGesture(guest.runtime)
            XCTAssertFalse(guest.model.clipboardPaused.contains(guest.runtime.id))
            let firstPush = try guest.singlePush()
            try guest.reply(to: firstPush, ok: true)

            // Subsequent gestures when not paused must not trigger extra pushes even if pasteboard changed.
            guest.pasteboard.clearContents()
            XCTAssertTrue(guest.pasteboard.setString("fixture host text", forType: .string))
            guest.model.noteUserGesture(guest.runtime)
            XCTAssertTrue(try guest.drainPushes().isEmpty, "gesture while already unpaused must not emit a push")
        }
    }

    /// Issue #534: pressing ⌘V in GuestDisplayView while clipboard-paused unpauses, coalesces the immediate
    /// gesture push and the paste push into a single clipboard_set via waiters, and holds the HID paste key
    /// until guestd replies.
    func testPausedCommandVInGuestDisplayViewCoalescesPushAndWaitsBeforeSendingPasteKey() throws {
        try withGuest { guest in
            guest.model.hostHooks.isAppActive = { true }
            guest.model.hostHooks.isMainWindowKey = { true }
            guest.model.showGuestBrowser(for: guest.runtime)
            XCTAssertTrue(guest.model.clipboardPaused.contains(guest.runtime.id))

            let view = GuestDisplayView(runtime: guest.runtime)
            view.inputRuntimeOverride = guest.runtime
            var hidEvents: [(NSEvent.EventType, UInt16)] = []
            view.hidEventSink = { hidEvents.append(($0.type, $0.keyCode)) }

            let cgDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true))
            cgDown.flags = .maskCommand
            let cmdVDown = try XCTUnwrap(NSEvent(cgEvent: cgDown))
            let cgUp = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false))
            cgUp.flags = .maskCommand
            let cmdVUp = try XCTUnwrap(NSEvent(cgEvent: cgUp))

            view.keyDown(with: cmdVDown)
            view.keyUp(with: cmdVUp)

            XCTAssertFalse(guest.model.clipboardPaused.contains(guest.runtime.id))
            let pushID = try guest.singlePush()
            XCTAssertTrue(hidEvents.isEmpty, "⌘V keyDown/keyUp must wait for clipboard_set reply")

            try guest.reply(to: pushID, ok: true)
            XCTAssertEqual(hidEvents.map(\.0), [.keyDown, .keyUp])
            XCTAssertEqual(hidEvents.map(\.1), [9, 9])
            XCTAssertTrue(try guest.drainPushes().isEmpty, "must not send a duplicate clipboard_set")
        }
    }

    private func withGuest(_ test: (Guest) throws -> Void) throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("fixture host text", forType: .string))
        try withGuest(pasteboard: pasteboard, test)
    }

    /// A fresh AppModel on an existing pasteboard, as after an app restart.
    private func withGuest(pasteboard: NSPasteboard, _ test: (Guest) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-push-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try AppModel(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        defer { model.shutdownControl() }
        model.clipboardOAuthCoordinator.hostPasteboard = { pasteboard }
        try withConnection(model: model, pasteboard: pasteboard, account: "push", test)
    }

    private func withConnection(model: AppModel, pasteboard: NSPasteboard, account: String,
                                _ test: (Guest) throws -> Void) throws {
        let config = AccountConfig(id: try XCTUnwrap(AccountID(account)), displayName: account,
                                   macAddress: "02:11:22:33:44:57", cpus: 2, memoryMiB: 2048,
                                   network: .offline, proxy: nil, machineIdB64: "AAAA")
        let saved = try model.store.save(config)
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail("socketpair failed") }
        defer { close(fds[0]); close(fds[1]) }
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        defer { writer.cancelAndDrain() }
        let runtime = model.added(saved)
        runtime.guest.adopt(writer: writer)
        let guest = Guest(model: model, runtime: runtime, pasteboard: pasteboard, writer: writer, peer: fds[1])
        guest.startNextVM()
        try test(guest)
    }

    @MainActor
    private struct Guest {
        let model: AppModel
        let runtime: AccountRuntime
        let pasteboard: NSPasteboard
        let writer: SerialFDWriter
        let peer: Int32
        let context = ClipboardPolicy.Context(syncEnabled: true, appActive: true, windowKey: true,
                                              isSelectedAccount: true, browserVisible: true)

        // Rotate the real runtime's VM ID but keep the injected transport alive so we can
        // force delayed replies. Normal teardown fails pending requests synchronously.
        func startNextVM() {
            let vm = runtime.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
            runtime.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
            runtime.confirmGuestStartup(for: vm, desktopReady: true)
            XCTAssertNil(runtime.lifecycleRefusal)
        }

        func push(context: ClipboardPolicy.Context? = nil, completion: (() -> Void)? = nil) {
            model.clipboardOAuthCoordinator.sendHostClipboard(to: runtime, context: context ?? self.context,
                                                             pasteboard: pasteboard, beforePaste: completion)
        }

        func copyInTerminal() {
            runtime.terminal.copyToHost("fixture host text")
        }

        func reply(to id: String, ok: Bool) throws {
            runtime.guest.handle(try JSONSerialization.data(withJSONObject: ["id": id, "ok": ok]))
        }

        func singlePush(file: StaticString = #filePath, line: UInt = #line) throws -> String {
            let ids = try drainPushes()
            return try XCTUnwrap(ids.count == 1 ? ids.first : nil, "Expected one clipboard_set, got \(ids.count)",
                                 file: file, line: line)
        }

        // Drain the writer's FIFO before inspecting the socket, including for zero-frame assertions.
        func drainPushes(expectedText: String = "fixture host text") throws -> [String] {
            let drained = DispatchSemaphore(value: 0)
            writer.afterPendingWrites { drained.signal() }
            XCTAssertEqual(drained.wait(timeout: .now() + 2), .success)
            var received = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = recv(peer, &buffer, buffer.count, MSG_DONTWAIT)
                if n < 0 && errno == EINTR { continue }
                if n < 0 && errno == EAGAIN { break }
                guard n > 0 else { throw CocoaError(.fileReadUnknown) }
                received.append(contentsOf: buffer.prefix(n))
            }
            return try received.split(separator: 0x0A).map { line in
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
                XCTAssertEqual(request["op"] as? String, "clipboard_set")
                XCTAssertEqual(request["text"] as? String, expectedText)
                return try XCTUnwrap(request["id"] as? String)
            }
        }
    }
}

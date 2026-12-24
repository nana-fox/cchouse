import AppKit
import CCHCore
import Darwin
import XCTest
@testable import CCHouseKit

/// GuestDisplayView as an NSTextInputClient (Issue #90). No VM is attached: the view's input runtime is overridden and
/// the guest channel writes into a socketpair, so the tests see every `ime_*` request and HID event the view emits.
@MainActor
final class GuestDisplayViewIMETests: XCTestCase {
    /// The guestd end of the control channel.
    private final class FakeGuestd {
        let fd: Int32
        private var buffer = Data()
        init(fd: Int32) { self.fd = fd }

        /// Next `count` `ime_*` requests (other ops such as clipboard pushes are skipped).
        func imeRequests(_ count: Int, timeout: TimeInterval = 2) -> [[String: Any]] {
            requests(count, timeout: timeout) { ($0["op"] as? String)?.hasPrefix("ime_") == true }
        }

        /// Next `count` `scroll` requests.
        func scrollRequests(_ count: Int, timeout: TimeInterval = 2) -> [[String: Any]] {
            // The view coalesces wheel events on the main queue. Keep it running
            // until the request arrives, including when the runner is under load.
            requests(count, timeout: timeout, pumpMain: true) { ($0["op"] as? String) == "scroll" }
        }

        private func requests(_ count: Int, timeout: TimeInterval, pumpMain: Bool = false, matching: ([String: Any]) -> Bool) -> [[String: Any]] {
            var out: [[String: Any]] = []
            let deadline = Date().addingTimeInterval(timeout)
            while out.count < count, Date() < deadline {
                var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if pumpMain { RunLoop.main.run(until: min(deadline, Date().addingTimeInterval(0.01))) }
                if poll(&ready, 1, pumpMain ? 0 : 50) == 1 {
                    var chunk = [UInt8](repeating: 0, count: 64 * 1024)
                    let n = read(fd, &chunk, chunk.count)
                    if n > 0 {
                        buffer.append(contentsOf: chunk[0..<n])
                        out += takeLines(matching: matching)
                    }
                }
            }
            return out
        }

        func noMoreIMERequests() -> Bool { imeRequests(1, timeout: 0.2).isEmpty }

        private func takeLines(matching: ([String: Any]) -> Bool) -> [[String: Any]] {
            var out: [[String: Any]] = []
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                   matching(obj) {
                    out.append(obj)
                }
            }
            return out
        }
    }

    private struct Harness {
        let view: GuestDisplayView
        let rt: AccountRuntime
        let guestd: FakeGuestd
        let log: HIDLog
        var hid: [(NSEvent.EventType, UInt16)] { log.events }

        /// Answers the next `ime_*` request (fails the test if none arrives).
        @MainActor func answerNext(file: StaticString = #filePath, line: UInt = #line) throws {
            answer(try XCTUnwrap(guestd.imeRequests(1).first, "expected an ime_* request", file: file, line: line))
        }

        @MainActor func answer(_ request: [String: Any], error: String? = nil) {
            var reply: [String: Any] = ["id": request["id"] as? String ?? "", "ok": error == nil]
            if let error { reply["error"] = error }
            rt.guest.handle(try! JSONSerialization.data(withJSONObject: reply))
        }
    }

    private func makeHarness() throws -> Harness {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw XCTSkip("socketpair failed") }
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        addTeardownBlock { writer.cancelAndDrain(); close(fds[0]); close(fds[1]) }
        let (view, rt) = try makeView(guest: GuestChannel(writer: writer))
        view.inputRuntimeOverride = rt
        let log = HIDLog()
        view.hidEventSink = { log.events.append(($0.type, $0.keyCode)) }
        return Harness(view: view, rt: rt, guestd: FakeGuestd(fd: fds[1]), log: log)
    }

    private func makeView(guest: GuestChannel? = nil) throws -> (GuestDisplayView, AccountRuntime) {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-ime-\(UUID().uuidString.prefix(8))")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: FileSecretStore(root: root))
        try store.prepareDirectories()
        let config = AccountConfig(id: AccountID("ime")!, displayName: "输入法", macAddress: "02:11:22:33:44:66", cpus: 2,
                                   memoryMiB: 2048, network: .offline, proxy: nil, createdAt: Date(timeIntervalSince1970: 0),
                                   machineIdB64: "AAAA", baseVersion: nil)
        let rt = AccountRuntime(config: config, store: store, guest: guest)
        return (rt.displayView(), rt)
    }

    private let editable = GuestIMEState(available: true, active: true, password: false, x: 420, y: 680, width: 2, height: 20,
                                         generation: 1)
    private let none = NSRange(location: NSNotFound, length: 0)

    private func key(_ type: NSEvent.EventType, _ keyCode: UInt16, _ chars: String = "a", repeat isARepeat: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                         characters: chars, charactersIgnoringModifiers: chars, isARepeat: isARepeat, keyCode: keyCode)!
    }

    func testViewIsTextInputClientAndLeavesSystemKeysToMacOS() throws {
        let (view, rt) = try makeView()
        XCTAssertFalse(view.capturesSystemKeys)
        XCTAssertTrue(view.conforms(to: NSTextInputClient.self))
        XCTAssertNotNil(view.inputContext)
        XCTAssertEqual(rt.imeState, .inactive)
        XCTAssertEqual(view.validAttributesForMarkedText(), [.underlineStyle, .markedClauseSegment])
    }

    func testMarkedTextLifecycle() throws {
        let h = try makeHarness()
        let (view, rt) = (h.view, h.rt)
        rt.applyIMEState(editable)
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(view.markedRange().location, NSNotFound)
        XCTAssertNil(view.attributedSubstring(forProposedRange: NSRange(location: 0, length: 1), actualRange: nil))

        view.setMarkedText("ni😀", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.markedRange(), NSRange(location: 0, length: 4))
        XCTAssertEqual(view.selectedRange(), NSRange(location: 4, length: 0))
        var actual = NSRange(location: 0, length: 0)
        XCTAssertEqual(view.attributedSubstring(forProposedRange: NSRange(location: 1, length: 10), actualRange: &actual)?.string, "i😀")
        XCTAssertEqual(actual, NSRange(location: 1, length: 3))

        // An emptied composition (Backspace over the last letter, Esc) ends it.
        view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(view.hasMarkedText())

        view.setMarkedText(NSAttributedString(string: "hao"), selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        view.insertText("好", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(view.hasMarkedText())

        view.setMarkedText("a", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        view.unmarkText()
        XCTAssertFalse(view.hasMarkedText())
    }

    func testFirstRectBeforeCompositionKeepsTheRequestedRange() throws {
        let h = try makeHarness()
        let (view, rt) = (h.view, h.rt)
        rt.applyIMEState(editable)
        var actual = NSRange(location: 7, length: 0)
        _ = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: &actual)
        XCTAssertEqual(actual, NSRange(location: 0, length: 0))

        view.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        _ = view.firstRect(forCharacterRange: NSRange(location: 5, length: 0), actualRange: &actual)
        XCTAssertEqual(actual, NSRange(location: 0, length: 5))
    }

    func testFirstRectFollowsGuestCaretAndFallsBackWithoutOne() throws {
        let (view, rt) = try makeView()
        // No window: 1x and view-local coordinates. X11 (420, 680)+20 in an 800 pt tall view → y = 100.
        rt.applyIMEState(editable)
        XCTAssertEqual(view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil),
                       NSRect(x: 420, y: 100, width: 2, height: 20))

        var unknown = editable
        unknown.height = 0
        rt.applyIMEState(unknown)
        XCTAssertEqual(view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil),
                       NSRect(x: 16, y: 400, width: 2, height: 20))
    }

    func testLeavingTheEditableFieldCancelsComposition() throws {
        let h = try makeHarness()
        let (view, rt) = (h.view, h.rt)
        rt.applyIMEState(editable)
        view.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        var password = editable
        password.password = true
        rt.applyIMEState(password)
        XCTAssertFalse(view.hasMarkedText())

        rt.applyIMEState(editable)
        view.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        var inactive = editable
        inactive.active = false
        rt.applyIMEState(inactive)
        XCTAssertFalse(view.hasMarkedText())

        // The bridge going away (guestd reconnect, stop) cancels too.
        rt.applyIMEState(editable)
        view.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        rt.applyIMEState(.inactive)
        XCTAssertFalse(view.hasMarkedText())

        // Caret moves inside the same field keep the composition.
        rt.applyIMEState(editable)
        view.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        var moved = editable
        moved.x += 30
        rt.applyIMEState(moved)
        XCTAssertTrue(view.hasMarkedText())
    }

    func testResignAndWindowRemovalClearComposition() throws {
        let h = try makeHarness()
        let (view, rt) = (h.view, h.rt)
        rt.applyIMEState(editable)
        view.setMarkedText("ma", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        _ = view.resignFirstResponder()
        XCTAssertFalse(view.hasMarkedText())

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        view.setMarkedText("ma", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        view.removeFromSuperview()
        XCTAssertFalse(view.hasMarkedText())
    }

    // MARK: P1-1 focus generation

    func testEveryIMERequestCarriesTheFocusGenerationItWasComposedFor() throws {
        let h = try makeHarness()
        var field = editable
        field.generation = 9
        h.rt.applyIMEState(field)
        h.view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        let preedit = h.guestd.imeRequests(1)
        XCTAssertEqual(preedit.first?["op"] as? String, "ime_preedit")
        XCTAssertEqual((preedit.first?["generation"] as? NSNumber)?.uint64Value, 9)
        h.answer(try XCTUnwrap(preedit.first))

        h.view.insertText("你", replacementRange: none)
        let commit = h.guestd.imeRequests(1)
        XCTAssertEqual(commit.first?["op"] as? String, "ime_commit")
        XCTAssertEqual(commit.first?["text"] as? String, "你")
        XCTAssertEqual((commit.first?["generation"] as? NSNumber)?.uint64Value, 9)
        h.answer(try XCTUnwrap(commit.first))

        h.view.setMarkedText("a", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        try h.answerNext()
        h.view.unmarkText()
        let reset = h.guestd.imeRequests(1)
        XCTAssertEqual(reset.first?["op"] as? String, "ime_reset")
        XCTAssertEqual((reset.first?["generation"] as? NSNumber)?.uint64Value, 9)
    }

    func testNoIMEWithoutAFocusGeneration() throws {
        let h = try makeHarness()
        var bridgeOnly = editable
        bridgeOnly.generation = 0 // ping.ime_bridge before the first ime_state
        h.rt.applyIMEState(bridgeOnly)
        h.view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        XCTAssertFalse(h.view.hasMarkedText())
        h.view.insertText("你", replacementRange: none)
        XCTAssertTrue(h.guestd.noMoreIMERequests())
    }

    func testFocusMovingToAnotherFieldDropsTheCompositionWithoutResettingTheNewField() throws {
        let h = try makeHarness()
        h.rt.applyIMEState(editable)
        h.view.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: none)
        try h.answerNext()

        var other = editable
        other.generation = 2
        other.x += 200
        h.rt.applyIMEState(other)
        XCTAssertFalse(h.view.hasMarkedText())
        XCTAssertTrue(h.guestd.noMoreIMERequests(), "the new focus must not get the old field's ime_reset")

        // The same field turning into a password field still clears its own preedit.
        h.view.setMarkedText("mi", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        try h.answerNext()
        var password = other
        password.password = true
        h.rt.applyIMEState(password)
        XCTAssertFalse(h.view.hasMarkedText())
        let reset = h.guestd.imeRequests(1)
        XCTAssertEqual(reset.first?["op"] as? String, "ime_reset")
        XCTAssertEqual((reset.first?["generation"] as? NSNumber)?.uint64Value, 2)
    }

    func testStaleFocusRefusalNeitherToastsNorStallsTheQueue() throws {
        let h = try makeHarness()
        h.rt.applyIMEState(editable)
        h.view.insertText("你", replacementRange: none)
        h.rt.applyIMEState(.inactive) // Return outside a field: plain HID, queued behind the commit
        h.view.keyDown(with: key(.keyDown, 36, "\r"))
        let commit = h.guestd.imeRequests(1)
        XCTAssertEqual(commit.first?["op"] as? String, "ime_commit")
        XCTAssertTrue(h.hid.isEmpty)
        h.answer(try XCTUnwrap(commit.first), error: "IME focus changed")
        XCTAssertEqual(h.hid.map(\.1), [36])
        XCTAssertNil(GuestIME.commitErrorToast(for: GuestChannelError(kind: .remote, message: "IME focus changed")))
    }

    // MARK: P2-1 vsock EOF

    func testGuestChannelDisconnectResetsIMEStateImmediately() throws {
        let h = try makeHarness()
        let instance = h.rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        h.rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        h.rt.applyIMEState(editable)
        h.view.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: none)
        XCTAssertTrue(h.view.hasMarkedText())

        h.rt.guest.dropConnection() // guestd EOF on vsock 1024
        XCTAssertEqual(h.rt.imeState, .inactive)
        XCTAssertFalse(h.view.hasMarkedText())
        XCTAssertFalse(h.rt.guest.isConnected)
    }

    // MARK: P2-2 key held across the HID → IME switch

    func testKeyPressedAsHIDIsReleasedAsHIDAfterTheInputMethodTookItsRepeats() throws {
        let h = try makeHarness()
        h.view.keyDown(with: key(.keyDown, 0)) // no editable field: HID
        XCTAssertEqual(h.hid.map(\.0), [.keyDown])

        // The page focuses an input while the key is still held; the repeats now go to the input method.
        h.rt.applyIMEState(editable)
        h.view.setMarkedText("a", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        h.view.keyDown(with: key(.keyDown, 0, repeat: true))
        XCTAssertEqual(h.hid.count, 1, "the repeat was the input method's")
        if let preedit = h.guestd.imeRequests(1).first { h.answer(preedit) }
        while let more = h.guestd.imeRequests(1, timeout: 0.2).first { h.answer(more) }

        h.view.keyUp(with: key(.keyUp, 0))
        XCTAssertEqual(h.hid.last?.0, .keyUp)
        XCTAssertEqual(h.hid.last?.1, 0)

        // A key the input method had from its first keyDown keeps its keyUp away from the guest.
        h.view.setMarkedText("b", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        h.view.keyDown(with: key(.keyDown, 11, "b"))
        while let more = h.guestd.imeRequests(1, timeout: 0.2).first { h.answer(more) }
        let before = h.hid.count
        h.view.keyUp(with: key(.keyUp, 11, "b"))
        XCTAssertEqual(h.hid.count, before)
    }

    // MARK: P2-3 text from outside keyDown

    func testMouseEmojiAndDictationTextNeedAnEditableNonPasswordField() throws {
        let h = try makeHarness()
        var password = editable
        password.password = true
        h.rt.applyIMEState(password)
        h.view.insertText("密", replacementRange: none)
        h.view.setMarkedText("mi", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        XCTAssertFalse(h.view.hasMarkedText())

        var inactive = editable
        inactive.active = false
        h.rt.applyIMEState(inactive)
        h.view.insertText("😀", replacementRange: none)
        h.view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        XCTAssertFalse(h.view.hasMarkedText())
        XCTAssertTrue(h.guestd.noMoreIMERequests())

        h.rt.applyIMEState(editable)
        h.view.insertText("😀", replacementRange: none)
        let commit = h.guestd.imeRequests(1)
        XCTAssertEqual(commit.first?["op"] as? String, "ime_commit")
        XCTAssertEqual(commit.first?["text"] as? String, "😀")
    }

    // MARK: P2-4 one queue for ime_* and HID

    func testNewPreeditNeverOvertakesAQueuedCommit() throws {
        let h = try makeHarness()
        h.rt.applyIMEState(editable)
        h.view.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        h.view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        h.view.setMarkedText("nih", selectedRange: NSRange(location: 3, length: 0), replacementRange: none)
        h.view.insertText("你", replacementRange: none)
        h.view.setMarkedText("h", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        h.view.unmarkText()

        var seen: [String] = []
        while let r = h.guestd.imeRequests(1, timeout: 0.5).first {
            seen.append("\(r["op"] as? String ?? "?"):\(r["text"] as? String ?? "")")
            XCTAssertTrue(h.guestd.noMoreIMERequests(), "one ime_* request in flight at a time")
            h.answer(r)
            if seen.count > 8 { break }
        }
        XCTAssertEqual(seen, ["ime_preedit:n", "ime_preedit:nih", "ime_commit:你", "ime_preedit:h", "ime_reset:"])
    }

    func testDisconnectFailsTheInFlightRequestAndReleasesTheQueue() throws {
        let h = try makeHarness()
        h.rt.applyIMEState(editable)
        h.view.insertText("你", replacementRange: none)
        h.rt.applyIMEState(.inactive)
        h.view.keyDown(with: key(.keyDown, 36, "\r"))
        XCTAssertEqual(h.guestd.imeRequests(1).count, 1)
        XCTAssertTrue(h.hid.isEmpty)
        h.rt.guest.dropConnection()
        XCTAssertEqual(h.hid.map(\.1), [36])
    }

    // MARK: P2-5 caret coordinates

    func testBackingScaleAndAnchorChangesInvalidateCaretCoordinates() throws {
        let h = try makeHarness()
        let start = h.view.caretInvalidations
        h.view.viewDidChangeBackingProperties()
        XCTAssertEqual(h.view.caretInvalidations, start + 1)

        var moved = editable
        h.rt.applyIMEState(moved)
        let afterCaret = h.view.caretInvalidations
        XCTAssertGreaterThan(afterCaret, start + 1)
        h.rt.applyIMEState(moved) // same caret: nothing to invalidate
        XCTAssertEqual(h.view.caretInvalidations, afterCaret)
        moved.y += 10
        h.rt.applyIMEState(moved)
        XCTAssertEqual(h.view.caretInvalidations, afterCaret + 1)

        // ⌘L moves the fallback anchor to the address bar.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(h.view)
        defer { h.view.removeFromSuperview() }
        XCTAssertTrue(window.makeFirstResponder(h.view))
        let before = h.view.caretInvalidations
        let cmdL = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                                    windowNumber: window.windowNumber, context: nil, characters: "l",
                                    charactersIgnoringModifiers: "l", isARepeat: false, keyCode: 37)!
        XCTAssertTrue(h.view.performKeyEquivalent(with: cmdL))
        XCTAssertNotNil(h.view.caretAnchor)
        XCTAssertGreaterThan(h.view.caretInvalidations, before)
    }

    // MARK: Host menu shortcuts (Issue #150)

    func testViewAndRestoreShortcutsStayWithTheHostMenu() throws {
        typealias V = GuestDisplayView
        for key in ["1", "2", "3"] {
            XCTAssertTrue(V.isHostShortcut(key: key, modifiers: [.command]), "⌘\(key) → 视图 menu")
            XCTAssertFalse(V.isHostShortcut(key: key, modifiers: [.command, .shift]), "⇧⌘\(key) → guest")
            XCTAssertFalse(V.isHostShortcut(key: key, modifiers: [.command, .option]), "⌥⌘\(key) → guest")
        }
        XCTAssertTrue(V.isHostShortcut(key: "R", modifiers: [.command, .shift]), "⇧⌘R → 从备份恢复账号…")
        XCTAssertTrue(V.isHostShortcut(key: "q", modifiers: [.command]))
        XCTAssertTrue(V.isHostShortcut(key: ",", modifiers: [.command]))
        // Only the exact menu masks: other chords on the same keys have no menu item and stay with the guest.
        XCTAssertFalse(V.isHostShortcut(key: ",", modifiers: [.command, .option]), "⌥⌘, → guest")
        XCTAssertFalse(V.isHostShortcut(key: "q", modifiers: [.command, .control]), "⌃⌘Q → guest")
        XCTAssertFalse(V.isHostShortcut(key: "h", modifiers: [.command, .option]), "⌥⌘H → guest")
        XCTAssertFalse(V.isHostShortcut(key: "`", modifiers: [.command]), "⌘` has no menu item → guest")
        XCTAssertFalse(V.isHostShortcut(key: "R", modifiers: [.command, .shift, .control]))
        // Ordinary browser shortcuts still go to the guest.
        XCTAssertFalse(V.isHostShortcut(key: "r", modifiers: [.command]), "⌘R reloads the guest page")
        XCTAssertFalse(V.isHostShortcut(key: "r", modifiers: [.command, .shift, .option]))
        for key in ["c", "v", "l", "t", "w", "4", "9"] {
            XCTAssertFalse(V.isHostShortcut(key: key, modifiers: [.command]), "⌘\(key) → guest")
        }
        XCTAssertFalse(V.isHostShortcut(key: "1", modifiers: []))

        // The focused view hands them back instead of typing them into the guest.
        let h = try makeHarness()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(h.view)
        defer { h.view.removeFromSuperview() }
        XCTAssertTrue(window.makeFirstResponder(h.view))
        func key(_ chars: String, _ flags: NSEvent.ModifierFlags, _ code: UInt16) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: window.windowNumber, context: nil, characters: chars,
                             charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
        }
        XCTAssertFalse(h.view.performKeyEquivalent(with: key("1", [.command], 18)))
        XCTAssertFalse(h.view.performKeyEquivalent(with: key("3", [.command], 20)))
        XCTAssertFalse(h.view.performKeyEquivalent(with: key("R", [.command, .shift], 15)))
        XCTAssertTrue(h.view.performKeyEquivalent(with: key("r", [.command], 15)), "⌘R still reaches the guest")
    }

    /// A real VM view's key monitor calls keyDown directly for ⌘ keys (no performKeyEquivalent, no menu pass):
    /// keyDown hands the host shortcuts to the main menu and keeps both key transitions off the guest.
    func testHostShortcutsReachingKeyDownRunTheMainMenu() throws {
        final class Target: NSObject, NSMenuItemValidation {
            var fired: [String] = []
            var enabled = true
            @objc func run(_ sender: NSMenuItem) { fired.append(sender.title) }
            func validateMenuItem(_ item: NSMenuItem) -> Bool { enabled }
        }
        let target = Target()
        let menu = NSMenu(), sub = NSMenu(), top = NSMenuItem()
        for (title, key, mods) in [("概览", "1", NSEvent.ModifierFlags.command), ("终端", "3", .command),
                                   ("设置", ",", .command), ("恢复", "r", [.command, .shift])] {
            let item = sub.addItem(withTitle: title, action: #selector(Target.run(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = mods
            item.target = target
        }
        top.submenu = sub
        menu.addItem(top)
        let app = NSApplication.shared, saved = app.mainMenu
        app.mainMenu = menu
        defer { app.mainMenu = saved }

        let h = try makeHarness()
        // Built from CGEvents so AppKit fills in the native characters (⇧⌘R: "r" / "R"), which NSMenu matches against.
        func key(_ code: CGKeyCode, _ flags: CGEventFlags, down: Bool = true) -> NSEvent {
            let cg = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
            cg.flags = flags
            return NSEvent(cgEvent: cg)!
        }
        let restore = key(15, [.maskCommand, .maskShift])
        XCTAssertEqual(restore.characters, "r")
        XCTAssertEqual(restore.charactersIgnoringModifiers, "R")
        for (code, flags) in [(CGKeyCode(18), CGEventFlags.maskCommand), (20, .maskCommand), (15, [.maskCommand, .maskShift])] {
            h.view.keyDown(with: key(code, flags))
            h.view.keyUp(with: key(code, flags, down: false))
        }
        XCTAssertEqual(target.fired, ["概览", "终端", "恢复"])
        XCTAssertTrue(h.hid.isEmpty, "no 1/3/R transition reaches the guest")

        // A disabled item (open sheet) still keeps the key out of the guest.
        target.enabled = false
        h.view.keyDown(with: key(18, .maskCommand))
        h.view.keyUp(with: key(18, .maskCommand, down: false))
        XCTAssertEqual(target.fired.count, 3)
        XCTAssertTrue(h.hid.isEmpty)
        target.enabled = true

        // Guest shortcuts and chords with no host menu item (⌥⌘1, ⌥⌘,, ⌘`) keep going to the guest.
        h.view.keyDown(with: key(15, .maskCommand))
        h.view.keyDown(with: key(18, [.maskCommand, .maskAlternate]))
        h.view.keyDown(with: key(43, [.maskCommand, .maskAlternate]))
        h.view.keyDown(with: key(50, .maskCommand))
        h.view.keyDown(with: key(37, .maskCommand))
        XCTAssertEqual(h.hid.map(\.1), [15, 18, 43, 50, 37])
        XCTAssertEqual(target.fired.count, 3)
    }

    // MARK: Guest ⌘ shortcuts reaching keyDown (Issue #158)

    /// Native ⌘ key events as a real VM view's key monitor delivers them: straight to keyDown / keyUp.
    private func cmdKey(_ code: CGKeyCode, shift: Bool = false, down: Bool = true, repeat isARepeat: Bool = false) -> NSEvent {
        let cg = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        cg.flags = shift ? [.maskCommand, .maskShift] : .maskCommand
        if isARepeat { cg.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        return NSEvent(cgEvent: cg)!
    }

    func testShiftCommandIOnKeyDownTogglesTheIMEBarAndNeverReachesTheGuest() throws {
        let h = try makeHarness()
        var toggles = 0
        h.view.toggleIMEAction = { toggles += 1 }
        h.view.keyDown(with: cmdKey(34, shift: true))
        h.view.keyDown(with: cmdKey(34, shift: true, repeat: true))
        h.view.keyUp(with: cmdKey(34, shift: true, down: false))
        XCTAssertEqual(toggles, 1, "auto-repeat does not toggle again")
        XCTAssertTrue(h.hid.isEmpty, "no I transition reaches the guest")
    }

    func testCommandVOnKeyDownPushesTheClipboardBeforeThePaste() throws {
        let h = try makeHarness()
        var pushes: [() -> Void] = []
        h.view.pushClipboard = { rt, done in
            XCTAssertTrue(rt === h.rt)
            XCTAssertTrue(h.hid.isEmpty, "the push starts before the guest sees V")
            pushes.append(done)
        }
        h.view.keyDown(with: cmdKey(9))
        XCTAssertEqual(pushes.count, 1)
        XCTAssertTrue(h.hid.isEmpty)
        try XCTUnwrap(pushes.first, "no clipboard push")()
        XCTAssertEqual(h.hid.map(\.0), [.keyDown])
        // Held: repeats go out as HID without another push.
        h.view.keyDown(with: cmdKey(9, repeat: true))
        XCTAssertEqual(pushes.count, 1)
        h.view.keyUp(with: cmdKey(9, down: false))
        XCTAssertEqual(h.hid.map(\.0), [.keyDown, .keyDown, .keyUp])
        XCTAssertEqual(Set(h.hid.map(\.1)), [9])
    }

    func testCommandVReleasedBeforeThePushLandsStillReachesTheGuestDownThenUp() throws {
        let h = try makeHarness()
        var pushes: [() -> Void] = []
        h.view.pushClipboard = { _, done in pushes.append(done) }
        h.view.keyDown(with: cmdKey(9))
        h.view.keyDown(with: cmdKey(9, repeat: true))
        h.view.keyUp(with: cmdKey(9, down: false))
        // A second quick press while the first push is still in flight waits behind it as its own paste.
        h.view.keyDown(with: cmdKey(9))
        h.view.keyUp(with: cmdKey(9, down: false))
        XCTAssertEqual(pushes.count, 1)
        XCTAssertTrue(h.hid.isEmpty, "nothing overtakes the clipboard push")
        try XCTUnwrap(pushes.first, "no clipboard push")()
        XCTAssertEqual(h.hid.map(\.0), [.keyDown, .keyDown, .keyUp], "never inverted, never stuck down")
        XCTAssertEqual(pushes.count, 2, "the second paste pushes once the first is out")
        pushes[1]()
        XCTAssertEqual(h.hid.map(\.0), [.keyDown, .keyDown, .keyUp, .keyDown, .keyUp])
        XCTAssertEqual(Set(h.hid.map(\.1)), [9])
    }

    /// Codex P1 on #160: letting go of ⌘ (or a V repeat without ⌘) while the push is in flight must not reach the guest
    /// before V goes down, or Chromium types a plain `v` instead of pasting.
    func testCommandReleaseDuringTheClipboardPushWaitsBehindThePaste() throws {
        let h = try makeHarness()
        var pushes: [() -> Void] = []
        h.view.pushClipboard = { _, done in pushes.append(done) }
        h.view.keyDown(with: cmdKey(9))
        let release = CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: false)!
        release.type = .flagsChanged
        release.flags = []
        h.view.flagsChanged(with: NSEvent(cgEvent: release)!)
        let plainRepeat = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true)!
        plainRepeat.flags = []
        plainRepeat.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        h.view.keyDown(with: NSEvent(cgEvent: plainRepeat)!)
        let plainUp = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false)!
        plainUp.flags = []
        h.view.keyUp(with: NSEvent(cgEvent: plainUp)!)
        XCTAssertTrue(h.hid.isEmpty, "the ⌘ release and the plain V wait for the paste")
        XCTAssertEqual(pushes.count, 1)
        try XCTUnwrap(pushes.first, "no clipboard push")()
        XCTAssertEqual(h.hid.map(\.0), [.keyDown, .flagsChanged, .keyDown, .keyUp])
        XCTAssertEqual(h.hid.map(\.1), [9, 55, 9, 9])
    }

    /// Codex P2 on #160: ⇧ let go while I is still held turns the repeats and the release into plain ⌘I / I events;
    /// they belong to the host's ⇧⌘I press all the same.
    func testShiftReleasedWhileShiftCommandIIsHeldKeepsTheRestOfThePressOffTheGuest() throws {
        let h = try makeHarness()
        var toggles = 0
        h.view.toggleIMEAction = { toggles += 1 }
        h.view.keyDown(with: cmdKey(34, shift: true))
        let shiftUp = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: false)!
        shiftUp.type = .flagsChanged
        shiftUp.flags = .maskCommand
        h.view.flagsChanged(with: NSEvent(cgEvent: shiftUp)!)
        h.view.keyDown(with: cmdKey(34, repeat: true))
        h.view.keyUp(with: cmdKey(34, down: false))
        XCTAssertEqual(toggles, 1)
        XCTAssertFalse(h.hid.contains { $0.1 == 34 }, "no I transition reaches the guest")
        // The next ordinary ⌘I press is the guest's again.
        h.view.keyDown(with: cmdKey(34))
        XCTAssertEqual(h.hid.last?.0, .keyDown)
        XCTAssertEqual(h.hid.last?.1, 34)
    }

    func testCommandVDropsThePasteWhenFocusLeftBeforeThePushLanded() throws {
        let h = try makeHarness()
        var pushes: [() -> Void] = []
        h.view.pushClipboard = { _, done in pushes.append(done) }
        h.view.keyDown(with: cmdKey(9))
        _ = h.view.resignFirstResponder()
        try XCTUnwrap(pushes.first, "no clipboard push")()
        XCTAssertTrue(h.hid.isEmpty, "a stale paste is not injected after focus left")
        // The rest of that held press stays off the guest too: no repeat, no orphan keyUp, no new push.
        h.view.keyDown(with: cmdKey(9, repeat: true))
        h.view.keyUp(with: cmdKey(9, down: false))
        XCTAssertTrue(h.hid.isEmpty)
        XCTAssertEqual(pushes.count, 1)
    }

    func testCommandLOnKeyDownMovesTheAnchorAndReachesTheGuest() throws {
        let h = try makeHarness()
        let before = h.view.caretInvalidations
        h.view.keyDown(with: cmdKey(37))
        h.view.keyUp(with: cmdKey(37, down: false))
        XCTAssertEqual(h.view.caretAnchor, NSRect(x: 160, y: 752, width: 2, height: 20))
        XCTAssertEqual(h.view.caretInvalidations, before + 1)
        XCTAssertEqual(h.hid.map(\.0), [.keyDown, .keyUp])
        XCTAssertEqual(h.hid.map(\.1), [37, 37])
    }

    func testCommandKeyOnKeyDownEndsTheCompositionBeforeReachingTheGuest() throws {
        let h = try makeHarness()
        h.rt.applyIMEState(editable)
        h.view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        try h.answerNext()
        h.view.keyDown(with: cmdKey(0)) // ⌘A
        XCTAssertFalse(h.view.hasMarkedText())
        let reset = h.guestd.imeRequests(1)
        XCTAssertEqual(reset.first?["op"] as? String, "ime_reset")
        XCTAssertTrue(h.hid.isEmpty, "⌘A waits behind the reset")
        h.answer(try XCTUnwrap(reset.first))
        h.view.keyUp(with: cmdKey(0, down: false))
        XCTAssertEqual(h.hid.map(\.0), [.keyDown, .keyUp])
        XCTAssertEqual(h.hid.map(\.1), [0, 0])
    }

    /// Any key as the VM view's key monitor delivers it, with exactly these modifiers.
    private func cgKey(_ code: CGKeyCode, _ flags: CGEventFlags = [], down: Bool = true, repeat isARepeat: Bool = false) -> NSEvent {
        let cg = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        cg.flags = flags
        if isARepeat { cg.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        return NSEvent(cgEvent: cg)!
    }

    /// Codex P2 (round 3) on #160: a paste canceled with the focus, V still held when the view gets it back: neither the
    /// plain V repeats nor the orphan keyUp reach the guest, and the next fresh press is the guest's again.
    func testCanceledPasteKeepsTheRestOfItsPressOffTheGuestAfterRefocus() throws {
        let h = try makeHarness()
        var pushes: [() -> Void] = []
        h.view.pushClipboard = { _, done in pushes.append(done) }
        h.view.keyDown(with: cmdKey(9))
        _ = h.view.resignFirstResponder()
        _ = h.view.becomeFirstResponder()
        h.view.flagsChanged(with: {
            let up = CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: false)!
            up.type = .flagsChanged
            up.flags = []
            return NSEvent(cgEvent: up)!
        }())
        h.view.keyDown(with: cgKey(9, repeat: true))
        h.view.keyDown(with: cgKey(9, repeat: true))
        h.view.keyUp(with: cgKey(9, down: false))
        try XCTUnwrap(pushes.first, "no clipboard push")() // the canceled push answering late changes nothing
        XCTAssertFalse(h.hid.contains { $0.1 == 9 }, "no V transition of the canceled press reaches the guest")

        h.view.keyDown(with: cgKey(9))
        h.view.keyUp(with: cgKey(9, down: false))
        XCTAssertEqual(h.hid.filter { $0.1 == 9 }.map(\.0), [.keyDown, .keyUp])
    }

    /// Codex P2 (round 3) on #160: a held `i` / `1` that the guest owns keeps going to the guest when ⇧⌘ / ⌘ joins
    /// mid-press, and its keyUp still releases it there (no host IME bar, no menu, nothing stuck down).
    func testGuestOwnedPressKeepsItsOwnerWhenHostShortcutModifiersJoinMidPress() throws {
        let h = try makeHarness()
        var toggles = 0
        h.view.toggleIMEAction = { toggles += 1 }
        for (code, flags) in [(CGKeyCode(34), CGEventFlags([.maskCommand, .maskShift])), (18, .maskCommand)] {
            h.view.keyDown(with: cgKey(code))
            h.view.keyDown(with: cgKey(code, flags, repeat: true))
            h.view.keyUp(with: cgKey(code, flags, down: false))
            XCTAssertEqual(h.hid.filter { $0.1 == UInt16(code) }.map(\.0), [.keyDown, .keyDown, .keyUp])
        }
        XCTAssertEqual(toggles, 0)
    }

    /// Codex P2 (round 4) on #160: an orphan repeat whose keyUp went to another window leaves no mark on the next press.
    func testFreshPressAfterAnOrphanRepeatReachesTheGuestDownAndUp() throws {
        let h = try makeHarness()
        h.view.keyDown(with: cgKey(9, repeat: true)) // its keyDown and keyUp belong to another window
        XCTAssertTrue(h.hid.isEmpty)
        h.view.keyDown(with: cgKey(9))
        h.view.keyUp(with: cgKey(9, down: false))
        XCTAssertEqual(h.hid.map(\.0), [.keyDown, .keyUp])
        XCTAssertEqual(h.hid.map(\.1), [9, 9])
    }

    /// Codex P2 (round 4) on #160: AppKit may offer the ⌘1 repeat of a guest-owned `1` as a key equivalent; it stays
    /// the guest's instead of switching the host tab, and its keyUp releases it in the guest.
    func testGuestOwnedRepeatOfferedAsKeyEquivalentNeverReachesTheMenu() throws {
        final class Target: NSObject {
            var fired = 0
            @objc func run(_ sender: NSMenuItem) { fired += 1 }
        }
        let target = Target()
        let menu = NSMenu(), sub = NSMenu(), top = NSMenuItem()
        let item = sub.addItem(withTitle: "概览", action: #selector(Target.run(_:)), keyEquivalent: "1")
        item.keyEquivalentModifierMask = .command
        item.target = target
        top.submenu = sub
        menu.addItem(top)
        let app = NSApplication.shared, saved = app.mainMenu
        app.mainMenu = menu
        defer { app.mainMenu = saved }

        let h = try makeHarness()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(h.view)
        defer { h.view.removeFromSuperview() }
        XCTAssertTrue(window.makeFirstResponder(h.view))

        h.view.keyDown(with: cgKey(18))
        XCTAssertTrue(h.view.performKeyEquivalent(with: cgKey(18, .maskCommand, repeat: true)))
        h.view.keyUp(with: cgKey(18, .maskCommand, down: false))
        XCTAssertEqual(target.fired, 0, "no 视图 tab switch for a guest-owned press")
        XCTAssertEqual(h.hid.map(\.0), [.keyDown, .keyDown, .keyUp])
        XCTAssertEqual(h.hid.map(\.1), [18, 18, 18])

        // A fresh ⌘1 is still the host's.
        XCTAssertFalse(h.view.performKeyEquivalent(with: cgKey(18, .maskCommand)))
    }

    /// Codex P2 (round 5) on #160: a host shortcut taking a key the guest still holds (its keyDown queued behind an
    /// ime_* request, or its keyUp lost to another window) releases that guest press first, in order.
    func testHostShortcutRetiresAnOutstandingGuestPressOfTheSameKey() throws {
        let h = try makeHarness()
        var toggles = 0
        h.view.toggleIMEAction = { toggles += 1 }

        // 2-down queued behind an in-flight commit, then ⌘2 claims 2.
        h.rt.applyIMEState(editable)
        h.view.insertText("你", replacementRange: none)
        h.rt.applyIMEState(.inactive)
        h.view.keyDown(with: cgKey(19))
        h.view.keyDown(with: cgKey(19, .maskCommand))
        h.view.keyUp(with: cgKey(19, .maskCommand, down: false))
        XCTAssertTrue(h.hid.isEmpty, "everything waits behind the commit")
        h.answer(try XCTUnwrap(h.guestd.imeRequests(1).first))
        XCTAssertEqual(h.hid.map(\.0), [.keyDown, .keyUp], "the queued 2-down is retired, ⌘2 adds nothing")
        XCTAssertEqual(h.hid.map(\.1), [19, 19])

        // A guest `i` whose keyUp went to another window, then ⇧⌘I claims it.
        h.view.keyDown(with: cgKey(34))
        h.view.keyDown(with: cgKey(34, [.maskCommand, .maskShift]))
        h.view.keyUp(with: cgKey(34, [.maskCommand, .maskShift], down: false))
        XCTAssertEqual(toggles, 1)
        XCTAssertEqual(h.hid.dropFirst(2).map(\.0), [.keyDown, .keyUp])
        XCTAssertEqual(h.hid.dropFirst(2).map(\.1), [34, 34])

        // Nothing is left owned: the next plain presses reach the guest down and up.
        h.view.keyDown(with: cgKey(19))
        h.view.keyUp(with: cgKey(19, down: false))
        h.view.keyDown(with: cgKey(34))
        h.view.keyUp(with: cgKey(34, down: false))
        XCTAssertEqual(h.hid.dropFirst(4).map(\.0), [.keyDown, .keyUp, .keyDown, .keyUp])
        XCTAssertEqual(h.hid.dropFirst(4).map(\.1), [19, 19, 34, 34])
    }

    /// Codex P2 (round 5) on #160: when AppKit delivers a fresh host shortcut through performKeyEquivalent while a
    /// guest press of the same key is still queued (behind an in-flight paste), claimHostKey retires the guest press
    /// in FIFO order and swallows later repeats of that host press.
    func testHostShortcutViaKeyEquivalentRetiresGuestPressAndSwallowsRepeats() throws {
        let h = try makeHarness()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(h.view)
        defer { h.view.removeFromSuperview() }
        XCTAssertTrue(window.makeFirstResponder(h.view))

        var pushes: [() -> Void] = []
        h.view.pushClipboard = { _, done in pushes.append(done) }
        h.view.keyDown(with: cmdKey(9))
        h.view.keyDown(with: cgKey(19)) // queued behind the in-flight paste

        XCTAssertFalse(h.view.performKeyEquivalent(with: cgKey(19, .maskCommand)))
        XCTAssertTrue(h.view.performKeyEquivalent(with: cgKey(19, .maskCommand, repeat: true)))
        h.view.keyUp(with: cgKey(19, .maskCommand, down: false))

        try XCTUnwrap(pushes.first, "no clipboard push")()
        XCTAssertEqual(h.hid.map(\.0), [.keyDown, .keyDown, .keyUp], "queued 2-down retired cleanly, repeat adds nothing")
        XCTAssertEqual(h.hid.map(\.1), [9, 19, 19])
    }

    // MARK: P2-6 NUL

    func testCommitWithNULEndsTheGuestPreeditInstead() throws {
        let h = try makeHarness()
        h.rt.applyIMEState(editable)
        h.view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        try h.answerNext()
        h.view.insertText("你\0好", replacementRange: none)
        XCTAssertFalse(h.view.hasMarkedText())
        let reset = h.guestd.imeRequests(1)
        XCTAssertEqual(reset.first?["op"] as? String, "ime_reset")
        XCTAssertEqual((reset.first?["generation"] as? NSNumber)?.uint64Value, 1)
        h.answer(try XCTUnwrap(reset.first))
        XCTAssertTrue(h.guestd.noMoreIMERequests(), "no ime_commit with a NUL")
    }

    func testMarkedTextWithNULClearsLocalAndGuestPreedit() throws {
        let h = try makeHarness()
        h.rt.applyIMEState(editable)
        h.view.setMarkedText("ni\0hao", selectedRange: NSRange(location: 6, length: 0), replacementRange: none)
        XCTAssertFalse(h.view.hasMarkedText())
        XCTAssertTrue(h.guestd.noMoreIMERequests())

        h.view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        try h.answerNext()
        h.view.setMarkedText("ni\0hao", selectedRange: NSRange(location: 6, length: 0), replacementRange: none)
        XCTAssertFalse(h.view.hasMarkedText())
        let reset = h.guestd.imeRequests(1)
        XCTAssertEqual(reset.first?["op"] as? String, "ime_reset")
        XCTAssertEqual((reset.first?["generation"] as? NSNumber)?.uint64Value, 1)
        h.answer(try XCTUnwrap(reset.first))
        XCTAssertTrue(h.guestd.noMoreIMERequests(), "no ime_preedit with a NUL")
    }

    func testOversizedMarkedTextClearsLocalAndGuestPreedit() throws {
        let h = try makeHarness()
        h.rt.applyIMEState(editable)
        h.view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        try h.answerNext()
        h.view.setMarkedText(String(repeating: "a", count: GuestProtocol.pasteMax + 1),
                               selectedRange: NSRange(location: 0, length: 0), replacementRange: none)
        XCTAssertFalse(h.view.hasMarkedText())
        let reset = h.guestd.imeRequests(1)
        XCTAssertEqual(reset.first?["op"] as? String, "ime_reset")
        XCTAssertEqual((reset.first?["generation"] as? NSNumber)?.uint64Value, 1)
        h.answer(try XCTUnwrap(reset.first))
        XCTAssertTrue(h.guestd.noMoreIMERequests(), "no oversized ime_preedit")
    }

    // MARK: Issue #438 — IME partial candidate selection, pause scroll, ⌘⇧V & detach DPI

    func testIMEPartialCandidateCommitPrecedesRemainingPreedit() throws {
        let h = try makeHarness()
        var field = editable
        field.generation = 7
        h.rt.applyIMEState(field)

        // Start a multi-syllable composition; keep its preedit in flight to verify queue ordering too.
        h.view.setMarkedText("womendeshijie", selectedRange: NSRange(location: 13, length: 0), replacementRange: none)
        let initialPreedit = try XCTUnwrap(h.guestd.imeRequests(1).first)
        XCTAssertEqual(initialPreedit["op"] as? String, "ime_preedit")

        // User picks candidate `1` ("我们"): macOS IME calls insertText then setMarkedText in one handleEvent.
        h.view.imeEventHandler = { [weak view = h.view, none = self.none] _ in
            view?.insertText("我们", replacementRange: none)
            view?.setMarkedText("de shi jie", selectedRange: NSRange(location: 10, length: 0), replacementRange: none)
            return true
        }
        h.view.keyDown(with: key(.keyDown, 18, "1"))
        h.view.keyUp(with: key(.keyUp, 18, "1"))
        XCTAssertTrue(h.view.hasMarkedText())
        XCTAssertEqual(h.view.markedRange(), NSRange(location: 0, length: 10))
        XCTAssertTrue(h.hid.isEmpty, "partial selection key press stays off HID")

        // Answer initial preedit, then verify commit arrives strictly BEFORE the remaining preedit.
        h.answer(initialPreedit)
        var seen: [(String, String, UInt64?)] = []
        while let r = h.guestd.imeRequests(1, timeout: 0.5).first {
            seen.append((
                r["op"] as? String ?? "?",
                r["text"] as? String ?? "",
                (r["generation"] as? NSNumber)?.uint64Value
            ))
            XCTAssertTrue(h.guestd.noMoreIMERequests(), "one ime_* request in flight at a time")
            h.answer(r)
            if seen.count > 4 { break }
        }
        XCTAssertEqual(seen.map { "\($0.0):\($0.1)" }, ["ime_commit:我们", "ime_preedit:de shi jie"])
        XCTAssertEqual(seen.map(\.2), [7, 7])
    }

    func testIMECommitFollowedByEmptyPreeditStillForwardsDirectASCII() throws {
        let h = try makeHarness()
        h.rt.applyIMEState(editable)
        h.view.imeEventHandler = { [weak view = h.view, none = self.none] _ in
            view?.insertText("a", replacementRange: none)
            view?.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: none)
            return true
        }
        h.view.keyDown(with: key(.keyDown, 0, "a"))
        XCTAssertEqual(h.hid.map(\.0), [.keyDown])
        XCTAssertEqual(h.hid.map(\.1), [0])
        XCTAssertTrue(h.guestd.noMoreIMERequests())
    }

    func testIMEPartialCommitThenPreeditThenUnmarkInsideSingleKeyDownNeverFallsBackToHID() throws {
        let h = try makeHarness()
        h.rt.applyIMEState(editable)
        h.view.imeEventHandler = { [weak view = h.view, none = self.none] _ in
            view?.insertText("我们", replacementRange: none)
            view?.setMarkedText("de", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
            view?.unmarkText()
            return true
        }
        h.view.keyDown(with: key(.keyDown, 18, "1"))
        h.view.keyUp(with: key(.keyUp, 18, "1"))
        XCTAssertTrue(h.hid.isEmpty)

        var seen: [String] = []
        while let r = h.guestd.imeRequests(1, timeout: 0.5).first {
            seen.append("\(r["op"] as? String ?? "?"):\(r["text"] as? String ?? "")")
            h.answer(r)
            if seen.count > 5 { break }
        }
        XCTAssertEqual(seen, ["ime_commit:我们", "ime_preedit:de", "ime_reset:"])
    }

    private func preciseScrollEvent(dy: Int32) -> NSEvent {
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: 0, wheel3: 0)!
        return NSEvent(cgEvent: cg)!
    }

    func testScrollDuringInteractionPauseDoesNotPermanentlyDegradeToFallback() throws {
        let h = try makeHarness()
        XCTAssertEqual(h.rt.guestScroll, .unknown)
        h.rt.guest.setInteractionsAllowed(false)

        let event = preciseScrollEvent(dy: 40)
        XCTAssertTrue(event.hasPreciseScrollingDeltas)
        let expectedDY = Int(Double(event.scrollingDeltaY) * ScrollMapper.unitsPerDetent / ScrollMapper.pointsPerDetent)

        func checkPausedScroll() {
            h.view.scrollWheel(with: event)
            // Keep interactions paused until the main queue has run past the
            // coalescing deadline, even if a busy main thread delays both blocks.
            let tick = expectation(description: "main queue after scroll coalescing")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { tick.fulfill() }
            wait(for: [tick], timeout: 2)
            XCTAssertTrue(h.guestd.scrollRequests(1, timeout: 0.05).isEmpty)
        }

        checkPausedScroll()
        XCTAssertEqual(h.rt.guestScroll, .unknown, "pause error before first scroll must not degrade to fallback")

        // Once the operation completes, trackpad scrolling succeeds over uinput.
        h.rt.guest.setInteractionsAllowed(true)
        h.view.scrollWheel(with: event)
        let scrollReq = try XCTUnwrap(h.guestd.scrollRequests(1, timeout: 1).first)
        XCTAssertEqual(scrollReq["op"] as? String, "scroll")
        XCTAssertEqual(scrollReq["dy"] as? Int, expectedDY, "paused input must not carry over")
        h.answer(scrollReq)
        XCTAssertEqual(h.rt.guestScroll, .uinput)

        // Another pause after uinput is established also preserves .uinput.
        h.rt.guest.setInteractionsAllowed(false)
        checkPausedScroll()
        XCTAssertEqual(h.rt.guestScroll, .uinput, "pause error must not permanently degrade hi-res scroll to fallback")
        h.rt.guest.setInteractionsAllowed(true)

        // A real guestd rejection still falls back to wheel-line emulation.
        h.view.scrollWheel(with: event)
        let unsupported = try XCTUnwrap(h.guestd.scrollRequests(1, timeout: 1).first)
        XCTAssertEqual(unsupported["dy"] as? Int, expectedDY, "paused input must not carry over")
        h.answer(unsupported, error: "unknown op")
        XCTAssertEqual(h.rt.guestScroll, .fallback)
    }

    func testScrollTransientClassificationDoesNotDependOnChineseCopy() {
        // All 5 host-side transient errors must not degrade hi-res scroll, even when Chinese copy changes.
        let transientSamples: [GuestChannelError] = [
            GuestChannelError(kind: .interactionsPaused, message: "环境操作期间暂停发送输入"),
            GuestChannelError(kind: .notReady, message: "环境尚未就绪"),
            GuestChannelError(kind: .timedOut, message: "环境响应超时"),
            GuestChannelError(kind: .disconnected, message: "环境连接已断开"),
            GuestChannelError(kind: .writeFailed, message: "通道写入失败"),
        ]
        for error in transientSamples {
            XCTAssertFalse(GuestDisplayView.shouldDegradeScroll(for: error), "transient error must not degrade scroll: \(error.kind)")
        }

        // Guestd rejections and client-side validation/encode errors still degrade to fallback,
        // even if a remote message happens to look like a legacy host string.
        let degradingSamples: [GuestChannelError] = [
            GuestChannelError(kind: .remote, message: "unknown op"),
            GuestChannelError(kind: .remote, message: "账号环境尚未就绪"),
            GuestChannelError(kind: .validationFailed, message: "invalid"),
            GuestChannelError(kind: .encodeFailed, message: "encode"),
            GuestChannelError(kind: .payloadTooLarge, message: "too large"),
        ]
        for error in degradingSamples {
            XCTAssertTrue(GuestDisplayView.shouldDegradeScroll(for: error), "non-transient error must degrade scroll: \(error.kind)")
        }
    }

    func testGuestChannelEmitsStructuredErrorKindsForHostFailures() {
        let channel = GuestChannel()
        var captured: [GuestChannelError] = []

        channel.setInteractionsAllowed(false)
        channel.send(.scroll(dx: 0, dy: 10)) { result in
            if case .failure(let error as GuestChannelError) = result { captured.append(error) }
        }
        channel.setInteractionsAllowed(true)
        channel.send(.scroll(dx: 0, dy: 10)) { result in
            if case .failure(let error as GuestChannelError) = result { captured.append(error) }
        }

        XCTAssertEqual(captured.map(\.kind), [.interactionsPaused, .notReady])
    }

    func testDetachingFromWindowDoesNotNotifyScreenChangedWithNil() throws {
        let h = try makeHarness()
        var reported: [NSScreen] = []
        h.view.reportScreenChanged = { _, screen in reported.append(screen) }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(h.view)
        if let screen = window.screen {
            XCTAssertTrue(reported.contains { $0 === screen }, "attaching to a window with a screen notifies screenChanged")
        }
        reported.removeAll()

        h.view.removeFromSuperview()
        XCTAssertTrue(reported.isEmpty, "detaching (window == nil) must not call screenChanged(nil)")

        let beforeInvalidations = h.view.caretInvalidations
        h.view.viewDidChangeBackingProperties()
        XCTAssertTrue(reported.isEmpty, "backing change while detached must not call screenChanged(nil)")
        XCTAssertEqual(h.view.caretInvalidations, beforeInvalidations + 1)
    }

    func testShiftCommandVOnKeyDownPushesTheClipboardBeforeThePaste() throws {
        let h = try makeHarness()
        var pushes: [() -> Void] = []
        var hidEvents: [(NSEvent.EventType, UInt16, NSEvent.ModifierFlags)] = []
        h.view.hidEventSink = {
            hidEvents.append(($0.type, $0.keyCode, $0.modifierFlags.intersection([.command, .shift, .option, .control])))
        }
        h.view.pushClipboard = { rt, done in
            XCTAssertTrue(rt === h.rt)
            XCTAssertTrue(hidEvents.isEmpty, "the clipboard push starts before the guest sees ⌘⇧V")
            pushes.append(done)
        }

        h.view.keyDown(with: cmdKey(9, shift: true))
        XCTAssertEqual(pushes.count, 1)
        XCTAssertTrue(hidEvents.isEmpty)

        // Releasing ⇧ and V while the push is in flight stays queued behind ⌘⇧V.
        let shiftUp = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: false)!
        shiftUp.type = .flagsChanged
        shiftUp.flags = .maskCommand
        h.view.flagsChanged(with: NSEvent(cgEvent: shiftUp)!)
        h.view.keyUp(with: cmdKey(9, shift: true, down: false))
        XCTAssertTrue(hidEvents.isEmpty)

        try XCTUnwrap(pushes.first, "no clipboard push for ⌘⇧V")()
        XCTAssertEqual(hidEvents.map(\.0), [.keyDown, .flagsChanged, .keyUp])
        XCTAssertEqual(hidEvents.map(\.1), [9, 56, 9])
        XCTAssertEqual(hidEvents.first?.2, [.command, .shift])

        // Repeats of held ⌘⇧V go out as HID without triggering another push.
        hidEvents.removeAll()
        h.view.keyDown(with: cmdKey(9, shift: true))
        XCTAssertEqual(pushes.count, 2)
        try XCTUnwrap(pushes.last)()
        h.view.keyDown(with: cmdKey(9, shift: true, repeat: true))
        XCTAssertEqual(pushes.count, 2, "auto-repeat must not re-push clipboard")
        h.view.keyUp(with: cmdKey(9, shift: true, down: false))
        XCTAssertEqual(hidEvents.map(\.0), [.keyDown, .keyDown, .keyUp])

        // AppKit performKeyEquivalent delivery of ⌘⇧V routes through the same clipboard push.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(h.view)
        defer { h.view.removeFromSuperview() }
        XCTAssertTrue(window.makeFirstResponder(h.view))
        hidEvents.removeAll()
        XCTAssertTrue(h.view.performKeyEquivalent(with: cmdKey(9, shift: true)))
        XCTAssertEqual(pushes.count, 3)
        XCTAssertTrue(hidEvents.isEmpty)
        try XCTUnwrap(pushes.last)()
        XCTAssertEqual(hidEvents.map(\.0), [.keyDown])
        XCTAssertEqual(hidEvents.first?.2, [.command, .shift])
    }
}

/// HID events the view emitted (reference type so the sink closure and the harness share it).
final class HIDLog {
    var events: [(NSEvent.EventType, UInt16)] = []
}

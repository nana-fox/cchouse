import AppKit
import CCHCore
import XCTest
@testable import CCHouseKit

/// GuestDisplayView as an NSTextInputClient (Issue #90). No VM is attached, so nothing reaches a guest:
/// these tests cover the host-side composition state and caret geometry.
@MainActor
final class GuestDisplayViewIMETests: XCTestCase {
    private func makeView() throws -> (GuestDisplayView, AccountRuntime) {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-ime-\(UUID().uuidString.prefix(8))")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: FileSecretStore(root: root))
        try store.prepareDirectories()
        let config = AccountConfig(id: AccountID("ime")!, displayName: "输入法", macAddress: "02:11:22:33:44:66", cpus: 2,
                                   memoryMiB: 2048, network: .offline, proxy: nil, createdAt: Date(timeIntervalSince1970: 0),
                                   machineIdB64: "AAAA", guestCapabilities: BaseManifest.required, baseVersion: nil)
        let rt = AccountRuntime(config: config, store: store)
        return (rt.displayView(), rt)
    }

    private let editable = GuestIMEState(available: true, active: true, password: false, x: 420, y: 680, width: 2, height: 20)

    func testViewIsTextInputClientAndLeavesSystemKeysToMacOS() throws {
        let (view, rt) = try makeView()
        XCTAssertFalse(view.capturesSystemKeys)
        XCTAssertTrue(view.conforms(to: NSTextInputClient.self))
        XCTAssertNotNil(view.inputContext)
        XCTAssertEqual(rt.imeState, .inactive)
        XCTAssertEqual(view.validAttributesForMarkedText(), [.underlineStyle, .markedClauseSegment])
    }

    func testMarkedTextLifecycle() throws {
        let (view, rt) = try makeView()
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
        let (view, rt) = try makeView()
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
        let (view, rt) = try makeView()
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
        let (view, rt) = try makeView()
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
}

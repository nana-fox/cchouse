import CoreGraphics
import Foundation
import XCTest
@testable import CCHCore

final class GuestIMETests: XCTestCase {
    func testGuestIMEStateInactiveDefaults() {
        let state = GuestIMEState.inactive
        XCTAssertFalse(state.available)
        XCTAssertFalse(state.active)
        XCTAssertFalse(state.password)
        XCTAssertEqual(state.x, 0)
        XCTAssertEqual(state.y, 0)
        XCTAssertEqual(state.width, 0)
        XCTAssertEqual(state.height, 0)
        XCTAssertEqual(state.generation, 0)
    }

    func testIMEProtocolEncodingAndValidation() throws {
        let preedit = GuestProtocol.Request.imePreedit(text: "你好😀", cursorBegin: 0, cursorEnd: 3, generation: 7)
        XCTAssertEqual(preedit.op, "ime_preedit")
        XCTAssertNil(preedit.validate())
        let preeditLine = try preedit.line(id: "11")
        XCTAssertEqual(preeditLine.last, 0x0A)
        let preeditObj = try XCTUnwrap(JSONSerialization.jsonObject(with: preeditLine.dropLast()) as? [String: Any])
        XCTAssertEqual(preeditObj["id"] as? String, "11")
        XCTAssertEqual(preeditObj["op"] as? String, "ime_preedit")
        XCTAssertEqual(preeditObj["text"] as? String, "你好😀")
        XCTAssertEqual(preeditObj["cursor_begin"] as? Int, 0)
        XCTAssertEqual(preeditObj["cursor_end"] as? Int, 3)
        XCTAssertEqual((preeditObj["generation"] as? NSNumber)?.uint64Value, 7)

        XCTAssertNil(GuestProtocol.Request.imePreedit(text: "", cursorBegin: 0, cursorEnd: 0, generation: 1).validate())
        XCTAssertNotNil(GuestProtocol.Request.imePreedit(text: "你好😀", cursorBegin: 0, cursorEnd: 4, generation: 1).validate())
        XCTAssertNotNil(GuestProtocol.Request.imePreedit(text: "abc", cursorBegin: -1, cursorEnd: 1, generation: 1).validate())
        XCTAssertNotNil(GuestProtocol.Request.imePreedit(text: "abc", cursorBegin: 2, cursorEnd: 1, generation: 1).validate())
        XCTAssertNotNil(GuestProtocol.Request.imePreedit(text: String(repeating: "a", count: GuestProtocol.pasteMax + 1),
                                                         cursorBegin: 0, cursorEnd: 0, generation: 1).validate())

        let commit = GuestProtocol.Request.imeCommit("中文上屏", generation: UInt64.max)
        XCTAssertEqual(commit.op, "ime_commit")
        XCTAssertNil(commit.validate())
        let commitLine = try commit.line(id: "12")
        XCTAssertEqual(commitLine.last, 0x0A)
        let commitObj = try XCTUnwrap(JSONSerialization.jsonObject(with: commitLine.dropLast()) as? [String: Any])
        XCTAssertEqual(commitObj["id"] as? String, "12")
        XCTAssertEqual(commitObj["op"] as? String, "ime_commit")
        XCTAssertEqual(commitObj["text"] as? String, "中文上屏")
        XCTAssertEqual((commitObj["generation"] as? NSNumber)?.uint64Value, UInt64.max)

        XCTAssertNotNil(GuestProtocol.Request.imeCommit("", generation: 1).validate())
        XCTAssertNotNil(GuestProtocol.Request.imeCommit(String(repeating: "中", count: 22_000), generation: 1).validate())

        let reset = GuestProtocol.Request.imeReset(generation: 3)
        XCTAssertEqual(reset.op, "ime_reset")
        XCTAssertNil(reset.validate())
        let resetLine = try reset.line(id: "13")
        XCTAssertEqual(resetLine.last, 0x0A)
        let resetObj = try XCTUnwrap(JSONSerialization.jsonObject(with: resetLine.dropLast()) as? [String: Any])
        XCTAssertEqual(resetObj["id"] as? String, "13")
        XCTAssertEqual(resetObj["op"] as? String, "ime_reset")
        XCTAssertEqual((resetObj["generation"] as? NSNumber)?.uint64Value, 3)
    }

    func testIMERequestsRequireAFocusGeneration() {
        XCTAssertNotNil(GuestProtocol.Request.imePreedit(text: "ni", cursorBegin: 2, cursorEnd: 2, generation: 0).validate())
        XCTAssertNotNil(GuestProtocol.Request.imePreedit(text: "", cursorBegin: 0, cursorEnd: 0, generation: 0).validate())
        XCTAssertNotNil(GuestProtocol.Request.imeCommit("你", generation: 0).validate())
        XCTAssertNotNil(GuestProtocol.Request.imeReset(generation: 0).validate())
        XCTAssertNil(GuestProtocol.Request.imeReset(generation: 1).validate())
    }

    func testIMERequestsRejectEmbeddedNUL() {
        XCTAssertNotNil(GuestProtocol.Request.imeCommit("a\0b", generation: 1).validate())
        XCTAssertNotNil(GuestProtocol.Request.imeCommit("\0", generation: 1).validate())
        XCTAssertNotNil(GuestProtocol.Request.imePreedit(text: "ni\0", cursorBegin: 0, cursorEnd: 0, generation: 1).validate())
        XCTAssertNil(GuestProtocol.Request.imeCommit("a b", generation: 1).validate())
    }

    func testDecodeIMEStateEvent() {
        let full = #"{"event":"ime_state","available":true,"active":true,"password":false,"x":420,"y":680,"width":2,"height":20,"generation":42}"#
        if case .event(.imeState(let state))? = GuestProtocol.decode(line: Data(full.utf8)) {
            XCTAssertEqual(state, GuestIMEState(available: true, active: true, password: false, x: 420, y: 680, width: 2, height: 20,
                                                generation: 42))
        } else {
            XCTFail("Expected ime_state event")
        }

        let minimal = #"{"event":"ime_state"}"#
        if case .event(.imeState(let state))? = GuestProtocol.decode(line: Data(minimal.utf8)) {
            XCTAssertEqual(state, .inactive)
        } else {
            XCTFail("Expected minimal ime_state event")
        }

        // Only a non-negative whole number is a generation; anything else means "no focus" (0).
        for bad in [#"true"#, #""7""#, #"-3"#, #"1.5"#, #"null"#] {
            let line = #"{"event":"ime_state","available":true,"active":true,"generation":"# + bad + "}"
            if case .event(.imeState(let state))? = GuestProtocol.decode(line: Data(line.utf8)) {
                XCTAssertEqual(state.generation, 0, bad)
            } else {
                XCTFail("Expected ime_state event for \(bad)")
            }
        }
        let big = #"{"event":"ime_state","generation":9007199254740993}"#
        if case .event(.imeState(let state))? = GuestProtocol.decode(line: Data(big.utf8)) {
            XCTAssertEqual(state.generation, 9_007_199_254_740_993)
        } else {
            XCTFail("Expected ime_state event")
        }
    }

    func testShouldBypassIME() {
        XCTAssertTrue(GuestIME.shouldBypassIME(hasMarkedText: false, hasCommand: true, hasControl: false))
        XCTAssertTrue(GuestIME.shouldBypassIME(hasMarkedText: true, hasCommand: true, hasControl: false))
        XCTAssertTrue(GuestIME.shouldBypassIME(hasMarkedText: false, hasCommand: false, hasControl: true))
        XCTAssertFalse(GuestIME.shouldBypassIME(hasMarkedText: true, hasCommand: false, hasControl: true))
        XCTAssertFalse(GuestIME.shouldBypassIME(hasMarkedText: false, hasCommand: false, hasControl: false))
    }

    func testShouldUseIMEForCurrentState() {
        // No bridge (inactive / older guestd): keys stay HID unless a composition is still open.
        XCTAssertFalse(GuestIME.shouldUseIMEForCurrentState(imeState: .inactive, hasMarkedText: false))
        XCTAssertTrue(GuestIME.shouldUseIMEForCurrentState(imeState: .inactive, hasMarkedText: true))
        let noBridge = GuestIMEState(available: false, active: true, password: false, x: 10, y: 20, width: 2, height: 18, generation: 1)
        XCTAssertFalse(GuestIME.shouldUseIMEForCurrentState(imeState: noBridge, hasMarkedText: false))
        let nonInput = GuestIMEState(available: true, active: false, password: false, x: 0, y: 0, width: 0, height: 0, generation: 1)
        XCTAssertFalse(GuestIME.shouldUseIMEForCurrentState(imeState: nonInput, hasMarkedText: false))
        XCTAssertTrue(GuestIME.shouldUseIMEForCurrentState(imeState: nonInput, hasMarkedText: true))
        let password = GuestIMEState(available: true, active: true, password: true, x: 10, y: 20, width: 2, height: 18, generation: 1)
        XCTAssertFalse(GuestIME.shouldUseIMEForCurrentState(imeState: password, hasMarkedText: false))
        XCTAssertTrue(GuestIME.shouldUseIMEForCurrentState(imeState: password, hasMarkedText: true))
        let normalInput = GuestIMEState(available: true, active: true, password: false, x: 10, y: 20, width: 2, height: 18, generation: 1)
        XCTAssertTrue(GuestIME.shouldUseIMEForCurrentState(imeState: normalInput, hasMarkedText: false))
        // An editable field without a focus generation (bridge just announced by ping) cannot take ime_* yet.
        var noGeneration = normalInput
        noGeneration.generation = 0
        XCTAssertFalse(GuestIME.shouldUseIMEForCurrentState(imeState: noGeneration, hasMarkedText: false))
    }

    func testFocusChangeCancelsComposition() {
        let field = GuestIMEState(available: true, active: true, password: false, x: 10, y: 20, width: 2, height: 18, generation: 5)
        XCTAssertFalse(GuestIME.shouldCancelComposition(compositionGeneration: 5, newState: field))
        var moved = field
        moved.x += 40
        XCTAssertFalse(GuestIME.shouldCancelComposition(compositionGeneration: 5, newState: moved))
        var otherField = field
        otherField.generation = 6
        XCTAssertTrue(GuestIME.shouldCancelComposition(compositionGeneration: 5, newState: otherField))
        var password = field
        password.password = true
        XCTAssertTrue(GuestIME.shouldCancelComposition(compositionGeneration: 5, newState: password))
        var inactive = field
        inactive.active = false
        XCTAssertTrue(GuestIME.shouldCancelComposition(compositionGeneration: 5, newState: inactive))
        XCTAssertTrue(GuestIME.shouldCancelComposition(compositionGeneration: 5, newState: .inactive))
    }

    func testShouldForwardDirectASCII() {
        XCTAssertTrue(GuestIME.shouldForwardDirectASCII(commit: "a", eventCharacters: "a", hasOptionModifier: false))
        XCTAssertTrue(GuestIME.shouldForwardDirectASCII(commit: " ", eventCharacters: " ", hasOptionModifier: false))
        XCTAssertTrue(GuestIME.shouldForwardDirectASCII(commit: "~", eventCharacters: "~", hasOptionModifier: false))
        XCTAssertFalse(GuestIME.shouldForwardDirectASCII(commit: "a", eventCharacters: "a", hasOptionModifier: true))
        XCTAssertFalse(GuestIME.shouldForwardDirectASCII(commit: "\n", eventCharacters: "\n", hasOptionModifier: false))
        XCTAssertFalse(GuestIME.shouldForwardDirectASCII(commit: "\t", eventCharacters: "\t", hasOptionModifier: false))
        XCTAssertFalse(GuestIME.shouldForwardDirectASCII(commit: "，", eventCharacters: ",", hasOptionModifier: false))
        XCTAssertFalse(GuestIME.shouldForwardDirectASCII(commit: "ab", eventCharacters: "ab", hasOptionModifier: false))
        XCTAssertFalse(GuestIME.shouldForwardDirectASCII(commit: "a", eventCharacters: nil, hasOptionModifier: false))
    }

    func testDecideKeyDownTruthTable() {
        // Pinyin start
        XCTAssertEqual(
            GuestIME.decideKeyDown(wasMarked: false, isMarkedNow: true, committedText: "",
                                   didCommand: false, handledByIME: true, eventCharacters: "n", hasOptionModifier: false),
            .consume
        )
        // Pinyin continue
        XCTAssertEqual(
            GuestIME.decideKeyDown(wasMarked: true, isMarkedNow: true, committedText: "",
                                   didCommand: false, handledByIME: true, eventCharacters: "i", hasOptionModifier: false),
            .consume
        )
        // Candidate selection commit
        XCTAssertEqual(
            GuestIME.decideKeyDown(wasMarked: true, isMarkedNow: false, committedText: "你好",
                                   didCommand: false, handledByIME: true, eventCharacters: " ", hasOptionModifier: false),
            .commit("你好")
        )
        // Enter commits single ASCII letter from marked text (must commit, not forwardHID)
        XCTAssertEqual(
            GuestIME.decideKeyDown(wasMarked: true, isMarkedNow: false, committedText: "n",
                                   didCommand: false, handledByIME: true, eventCharacters: "n", hasOptionModifier: false),
            .commit("n")
        )
        // Backspace or Esc cancels composition
        XCTAssertEqual(
            GuestIME.decideKeyDown(wasMarked: true, isMarkedNow: false, committedText: "",
                                   didCommand: true, handledByIME: true, eventCharacters: "\u{1b}", hasOptionModifier: false),
            .consume
        )
        XCTAssertEqual(
            GuestIME.decideKeyDown(wasMarked: true, isMarkedNow: false, committedText: "",
                                   didCommand: false, handledByIME: true, eventCharacters: "\u{7f}", hasOptionModifier: false),
            .consume
        )
        // Chinese punctuation without prior marked text
        XCTAssertEqual(
            GuestIME.decideKeyDown(wasMarked: false, isMarkedNow: false, committedText: "，",
                                   didCommand: false, handledByIME: true, eventCharacters: ",", hasOptionModifier: false),
            .commit("，")
        )
        // Direct English ASCII
        XCTAssertEqual(
            GuestIME.decideKeyDown(wasMarked: false, isMarkedNow: false, committedText: "a",
                                   didCommand: false, handledByIME: true, eventCharacters: "a", hasOptionModifier: false),
            .forwardHID
        )
        // Option-modified symbol/ASCII goes through commit
        XCTAssertEqual(
            GuestIME.decideKeyDown(wasMarked: false, isMarkedNow: false, committedText: "a",
                                   didCommand: false, handledByIME: true, eventCharacters: "a", hasOptionModifier: true),
            .commit("a")
        )
        // Unmarked command (Enter / Backspace / Arrows)
        XCTAssertEqual(
            GuestIME.decideKeyDown(wasMarked: false, isMarkedNow: false, committedText: "",
                                   didCommand: true, handledByIME: true, eventCharacters: "\r", hasOptionModifier: false),
            .forwardHID
        )
        // Unmarked unhandled key
        XCTAssertEqual(
            GuestIME.decideKeyDown(wasMarked: false, isMarkedNow: false, committedText: "",
                                   didCommand: false, handledByIME: false, eventCharacters: "", hasOptionModifier: false),
            .forwardHID
        )
        // Unmarked key swallowed by IME (e.g. Shift+Space or mode toggle)
        XCTAssertEqual(
            GuestIME.decideKeyDown(wasMarked: false, isMarkedNow: false, committedText: "",
                                   didCommand: false, handledByIME: true, eventCharacters: "", hasOptionModifier: false),
            .consume
        )
    }

    func testCapsLockFlagsChangedSuppression() {
        var last = false
        XCTAssertTrue(GuestIME.shouldSuppressCapsLockFlagsChanged(keyCode: 57, capsLockOn: false, lastCapsLockOn: &last))
        XCTAssertFalse(last)

        XCTAssertFalse(GuestIME.shouldSuppressCapsLockFlagsChanged(keyCode: 57, capsLockOn: true, lastCapsLockOn: &last))
        XCTAssertTrue(last)

        XCTAssertTrue(GuestIME.shouldSuppressCapsLockFlagsChanged(keyCode: 57, capsLockOn: true, lastCapsLockOn: &last))
        XCTAssertFalse(GuestIME.shouldSuppressCapsLockFlagsChanged(keyCode: 56, capsLockOn: false, lastCapsLockOn: &last))
        XCTAssertFalse(last)
    }

    func testScalarOffsetsFromUTF16Range() {
        let text = "a你好😀b"
        // UTF-16: a(1) 你(1) 好(1) 😀(2) b(1) -> length 6
        // Scalars: a(1) 你(1) 好(1) 😀(1) b(1) -> count 5
        XCTAssertEqual(GuestIME.scalarOffsets(forUTF16Range: NSRange(location: 0, length: 0), in: text).begin, 0)
        XCTAssertEqual(GuestIME.scalarOffsets(forUTF16Range: NSRange(location: 0, length: 0), in: text).end, 0)

        let midChinese = GuestIME.scalarOffsets(forUTF16Range: NSRange(location: 1, length: 2), in: text)
        XCTAssertEqual(midChinese.begin, 1)
        XCTAssertEqual(midChinese.end, 3)

        // Mid-surrogate boundary: location 4 is inside 😀 (UTF-16 offsets 3..<5)
        let midEmoji = GuestIME.scalarOffsets(forUTF16Range: NSRange(location: 4, length: 2), in: text)
        XCTAssertEqual(midEmoji.begin, 3)
        XCTAssertEqual(midEmoji.end, 5)

        let notFound = GuestIME.scalarOffsets(forUTF16Range: NSRange(location: NSNotFound, length: 0), in: text)
        XCTAssertEqual(notFound.begin, 5)
        XCTAssertEqual(notFound.end, 5)

        let clamped = GuestIME.scalarOffsets(forUTF16Range: NSRange(location: 2, length: Int.max), in: text)
        XCTAssertEqual(clamped.begin, 2)
        XCTAssertEqual(clamped.end, 5)
    }

    func testViewCaretRectConversionAndClamping() {
        XCTAssertNil(GuestIME.viewCaretRect(fromGuestPixelRect: (0, 0, 2, 0), scale: 2, viewSize: CGSize(width: 1280, height: 800)))
        XCTAssertNil(GuestIME.viewCaretRect(fromGuestPixelRect: (0, 0, 2, 20), scale: 0, viewSize: CGSize(width: 1280, height: 800)))
        XCTAssertNil(GuestIME.viewCaretRect(fromGuestPixelRect: (0, 0, 2, 20), scale: 2, viewSize: CGSize(width: 0, height: 800)))

        // 1x scale: (420, 680, 1, 20) in 1280x800 -> lw=2, lh=20, lx=420, ly=800-700=100
        let rect1x = GuestIME.viewCaretRect(fromGuestPixelRect: (420, 680, 1, 20), scale: 1, viewSize: CGSize(width: 1280, height: 800))
        XCTAssertEqual(rect1x, CGRect(x: 420, y: 100, width: 2, height: 20))

        // 2x Retina scale: (420, 680, 2, 16) in 1280x800 -> lx=210, lw=2 (min 2), lh=12 (min 12), ly=800-348=452
        let rect2x = GuestIME.viewCaretRect(fromGuestPixelRect: (420, 680, 2, 16), scale: 2, viewSize: CGSize(width: 1280, height: 800))
        XCTAssertEqual(rect2x, CGRect(x: 210, y: 452, width: 2, height: 12))

        // Clamp negative and out-of-bounds coordinates
        let clampedNeg = GuestIME.viewCaretRect(fromGuestPixelRect: (-50, -50, 2, 20), scale: 1, viewSize: CGSize(width: 500, height: 400))
        XCTAssertEqual(clampedNeg, CGRect(x: 0, y: 380, width: 2, height: 20))

        let clampedMax = GuestIME.viewCaretRect(fromGuestPixelRect: (2000, 2000, 2, 20), scale: 1, viewSize: CGSize(width: 500, height: 400))
        XCTAssertEqual(clampedMax, CGRect(x: 498, y: 0, width: 2, height: 20))
    }

    func testCommitErrorToastMapping() {
        // Silent errors: interactionsPaused, notReady, and guestd "IME focus changed" — independent of Chinese wording.
        XCTAssertNil(GuestIME.commitErrorToast(for: GuestChannelError(kind: .interactionsPaused, message: "账号操作期间暂停发送输入")))
        XCTAssertNil(GuestIME.commitErrorToast(for: GuestChannelError(kind: .interactionsPaused, message: "环境操作期间暂停发送输入")))
        XCTAssertNil(GuestIME.commitErrorToast(for: GuestChannelError(kind: .notReady, message: "账号环境尚未就绪")))
        XCTAssertNil(GuestIME.commitErrorToast(for: GuestChannelError(kind: .notReady, message: "环境尚未就绪")))
        XCTAssertNil(GuestIME.commitErrorToast(for: GuestChannelError(kind: .remote, message: "IME focus changed")))

        // Non-silent errors: timeout, disconnect, write failure, and other guestd errors still toast.
        XCTAssertEqual(
            GuestIME.commitErrorToast(for: GuestChannelError(kind: .timedOut, message: "账号环境响应超时")),
            "输入失败：账号环境响应超时"
        )
        XCTAssertEqual(
            GuestIME.commitErrorToast(for: GuestChannelError(kind: .timedOut, message: "环境响应超时")),
            "输入失败：环境响应超时"
        )
        XCTAssertEqual(
            GuestIME.commitErrorToast(for: GuestChannelError(kind: .disconnected, message: "环境连接已断开")),
            "输入失败：环境连接已断开"
        )
        XCTAssertEqual(
            GuestIME.commitErrorToast(for: GuestChannelError(kind: .writeFailed, message: "写入失败")),
            "输入失败：写入失败"
        )
        XCTAssertEqual(
            GuestIME.commitErrorToast(for: GuestChannelError(kind: .remote, message: "ibus bridge unavailable")),
            "输入失败：ibus bridge unavailable"
        )
        // A remote error carrying a lookalike host message must NOT be misclassified as silent.
        XCTAssertEqual(
            GuestIME.commitErrorToast(for: GuestChannelError(kind: .remote, message: "账号环境尚未就绪")),
            "输入失败：账号环境尚未就绪"
        )
    }

    func testGuestChannelErrorScrollTransientPolicyIsDecoupledFromCopy() {
        for kind: GuestChannelError.Kind in [.interactionsPaused, .notReady, .timedOut, .disconnected, .writeFailed] {
            XCTAssertTrue(GuestChannelError(kind: kind, message: "任意新文案").isTransientScrollError, "\(kind)")
        }
        for kind: GuestChannelError.Kind in [.validationFailed, .encodeFailed, .payloadTooLarge, .remote] {
            XCTAssertFalse(GuestChannelError(kind: kind, message: "账号环境响应超时").isTransientScrollError, "\(kind)")
        }
    }

    func testGuestInputQueueOrderingCoalescingChunkingAndReset() {
        var queue = GuestInputQueue<String>(maxPasteBytes: 6)

        // Commit starts in-flight; subsequent HID and commits queue behind it.
        XCTAssertEqual(queue.enqueueCommit("hi", generation: 1), [.commit(text: "hi", generation: 1)])
        XCTAssertEqual(queue.enqueueHIDKeyDown("RetDown"), [])
        XCTAssertEqual(queue.enqueueHIDKeyUp("RetUp"), [])
        XCTAssertEqual(queue.enqueueCommit("ab", generation: 1), [])
        XCTAssertEqual(queue.enqueueCommit("cd", generation: 1), []) // coalesced into "abcd" (4 <= 6 bytes)
        XCTAssertEqual(queue.enqueueCommit("efg", generation: 1), []) // "abcdefg" > 6, stays separate

        // First commit finishes: drains HID events and starts next commit.
        XCTAssertEqual(queue.requestDidFinish(), [.hidKeyDown("RetDown"), .hidKeyUp("RetUp"), .commit(text: "abcd", generation: 1)])
        XCTAssertEqual(queue.requestDidFinish(), [.commit(text: "efg", generation: 1)])
        XCTAssertEqual(queue.requestDidFinish(), [])

        // Commits for different focus generations never merge.
        XCTAssertEqual(queue.enqueueCommit("x", generation: 1), [.commit(text: "x", generation: 1)])
        XCTAssertEqual(queue.enqueueCommit("y", generation: 1), [])
        XCTAssertEqual(queue.enqueueCommit("z", generation: 2), [])
        XCTAssertEqual(queue.requestDidFinish(), [.commit(text: "y", generation: 1)])
        XCTAssertEqual(queue.requestDidFinish(), [.commit(text: "z", generation: 2)])
        XCTAssertEqual(queue.requestDidFinish(), [])

        // Multi-byte UTF-8 chunking never splits inside a character.
        var utf8Queue = GuestInputQueue<Int>(maxPasteBytes: 5)
        // "你好" is 6 bytes (3+3), so max 5 bytes splits into "你" and "好".
        XCTAssertEqual(utf8Queue.enqueueCommit("你好", generation: 1), [.commit(text: "你", generation: 1)])
        XCTAssertEqual(utf8Queue.requestDidFinish(), [.commit(text: "好", generation: 1)])
        XCTAssertEqual(utf8Queue.requestDidFinish(), [])

        // Reset clears in-flight and queued actions.
        XCTAssertEqual(utf8Queue.enqueueCommit("ab", generation: 1), [.commit(text: "ab", generation: 1)])
        XCTAssertEqual(utf8Queue.enqueueHIDKeyDown(1), [])
        utf8Queue.reset()
        XCTAssertEqual(utf8Queue.requestDidFinish(), [])
        XCTAssertEqual(utf8Queue.enqueueHIDKeyDown(2), [.hidKeyDown(2)])
    }

    func testGuestInputQueueSerializesEveryIMERequestWithHIDKeys() {
        var queue = GuestInputQueue<String>()

        // A preedit holds the queue like a commit: nothing overtakes it.
        XCTAssertEqual(queue.enqueuePreedit(text: "n", cursorBegin: 1, cursorEnd: 1, generation: 4),
                       [.preedit(text: "n", cursorBegin: 1, cursorEnd: 1, generation: 4)])
        XCTAssertEqual(queue.enqueueCommit("你", generation: 4), [])
        XCTAssertEqual(queue.enqueuePreedit(text: "h", cursorBegin: 1, cursorEnd: 1, generation: 4), [])
        XCTAssertEqual(queue.enqueueReset(generation: 4), [])
        XCTAssertEqual(queue.enqueueHIDKeyDown("EnterDown"), [])
        XCTAssertEqual(queue.enqueueHIDKeyUp("EnterUp"), [])

        // commit → preedit → reset → HID, one IME request at a time, never reordered.
        XCTAssertEqual(queue.requestDidFinish(), [.commit(text: "你", generation: 4)])
        XCTAssertEqual(queue.requestDidFinish(), [.preedit(text: "h", cursorBegin: 1, cursorEnd: 1, generation: 4)])
        XCTAssertEqual(queue.requestDidFinish(), [.reset(generation: 4)])
        XCTAssertEqual(queue.requestDidFinish(), [.hidKeyDown("EnterDown"), .hidKeyUp("EnterUp")])
        XCTAssertEqual(queue.requestDidFinish(), [])
    }

    func testGuestInputQueuePasteHoldsLaterKeysUntilItsClipboardPushFinishes() {
        var queue = GuestInputQueue<String>()
        XCTAssertEqual(queue.enqueueHIDKeyDown("CmdDown"), [.hidKeyDown("CmdDown")])
        XCTAssertEqual(queue.enqueuePaste("VDown"), [.paste("VDown")])
        // The ⌘ release, V's keyUp and an IME request typed meanwhile all wait for the paste.
        XCTAssertEqual(queue.enqueueHIDKeyDown("CmdUp"), [])
        XCTAssertEqual(queue.enqueueHIDKeyUp("VUp"), [])
        XCTAssertEqual(queue.enqueueCommit("你", generation: 2), [])
        XCTAssertEqual(queue.requestDidFinish(), [.hidKeyDown("CmdUp"), .hidKeyUp("VUp"), .commit(text: "你", generation: 2)])
        // A paste behind an in-flight IME request waits its turn too.
        XCTAssertEqual(queue.enqueuePaste("VDown2"), [])
        XCTAssertEqual(queue.requestDidFinish(), [.paste("VDown2")])
        queue.reset()
        XCTAssertEqual(queue.enqueueHIDKeyDown("A"), [.hidKeyDown("A")], "reset drops the pending paste barrier")
    }

    func testGuestInputQueueCoalescesWaitingPreeditsPerGeneration() {
        var queue = GuestInputQueue<String>()
        XCTAssertEqual(queue.enqueuePreedit(text: "n", cursorBegin: 1, cursorEnd: 1, generation: 4),
                       [.preedit(text: "n", cursorBegin: 1, cursorEnd: 1, generation: 4)])
        // Fast typing while "n" is in flight: only the newest waiting preedit survives.
        XCTAssertEqual(queue.enqueuePreedit(text: "ni", cursorBegin: 2, cursorEnd: 2, generation: 4), [])
        XCTAssertEqual(queue.enqueuePreedit(text: "nih", cursorBegin: 3, cursorEnd: 3, generation: 4), [])
        XCTAssertEqual(queue.enqueuePreedit(text: "niha", cursorBegin: 4, cursorEnd: 4, generation: 4), [])
        // A commit in between is a barrier: the preedit after it is not merged into the one before.
        XCTAssertEqual(queue.enqueueCommit("你", generation: 4), [])
        XCTAssertEqual(queue.enqueuePreedit(text: "h", cursorBegin: 1, cursorEnd: 1, generation: 4), [])
        // Another focus generation is never merged either.
        XCTAssertEqual(queue.enqueuePreedit(text: "a", cursorBegin: 1, cursorEnd: 1, generation: 5), [])

        XCTAssertEqual(queue.requestDidFinish(), [.preedit(text: "niha", cursorBegin: 4, cursorEnd: 4, generation: 4)])
        XCTAssertEqual(queue.requestDidFinish(), [.commit(text: "你", generation: 4)])
        XCTAssertEqual(queue.requestDidFinish(), [.preedit(text: "h", cursorBegin: 1, cursorEnd: 1, generation: 4)])
        XCTAssertEqual(queue.requestDidFinish(), [.preedit(text: "a", cursorBegin: 1, cursorEnd: 1, generation: 5)])
        XCTAssertEqual(queue.requestDidFinish(), [])
    }
}

import CoreGraphics
import Foundation

/// Pure host-side IME routing, coordinate mapping, and error presentation logic.
public enum GuestIME {
    public enum KeyDecision: Equatable, Sendable {
        case commit(String)
        case consume
        case forwardHID
    }

    public static func shouldBypassIME(hasMarkedText: Bool, hasCommand: Bool, hasControl: Bool) -> Bool {
        if hasCommand { return true }
        return hasControl && !hasMarkedText
    }

    /// The macOS input method only runs for an editable, non-password guest field behind the IBus bridge
    /// (or to finish a composition already in progress); everything else is plain HID.
    public static func shouldUseIMEForCurrentState(imeState: GuestIMEState, hasMarkedText: Bool) -> Bool {
        if hasMarkedText { return true }
        return imeState.available && imeState.active && !imeState.password
    }

    public static func shouldForwardDirectASCII(commit: String, eventCharacters: String?, hasOptionModifier: Bool) -> Bool {
        guard !hasOptionModifier, let eventCharacters, commit == eventCharacters else { return false }
        var scalars = commit.unicodeScalars.makeIterator()
        guard let first = scalars.next(), scalars.next() == nil else { return false }
        return (0x20...0x7E).contains(first.value)
    }

    public static func decideKeyDown(
        wasMarked: Bool,
        isMarkedNow: Bool,
        committedText: String,
        didCommand: Bool,
        handledByIME: Bool,
        eventCharacters: String?,
        hasOptionModifier: Bool
    ) -> KeyDecision {
        if !committedText.isEmpty {
            if !wasMarked && !isMarkedNow && shouldForwardDirectASCII(
                commit: committedText,
                eventCharacters: eventCharacters,
                hasOptionModifier: hasOptionModifier
            ) {
                return .forwardHID
            }
            return .commit(committedText)
        }
        if isMarkedNow || wasMarked { return .consume }
        if didCommand || !handledByIME { return .forwardHID }
        return .consume
    }

    public static func shouldSuppressCapsLockFlagsChanged(
        keyCode: UInt16,
        capsLockOn: Bool,
        lastCapsLockOn: inout Bool
    ) -> Bool {
        if keyCode == 57 && capsLockOn == lastCapsLockOn {
            return true
        }
        lastCapsLockOn = capsLockOn
        return false
    }

    public static func scalarOffsets(forUTF16Range range: NSRange, in string: String) -> (begin: Int, end: Int) {
        let totalScalars = string.unicodeScalars.count
        guard range.location != NSNotFound, range.location >= 0 else {
            return (totalScalars, totalScalars)
        }
        let utf16Length = string.utf16.count
        let clampedStart = min(range.location, utf16Length)
        let clampedLength = max(0, min(range.length, utf16Length - clampedStart))
        let clampedEnd = clampedStart + clampedLength

        var utf16Offset = 0
        var scalarIndex = 0
        var beginScalar: Int?
        var endScalar: Int?

        for scalar in string.unicodeScalars {
            let nextUTF16 = utf16Offset + scalar.utf16.count
            if beginScalar == nil && clampedStart <= utf16Offset {
                beginScalar = scalarIndex
            } else if beginScalar == nil && clampedStart < nextUTF16 {
                // Mid-surrogate: snap to the start of this scalar.
                beginScalar = scalarIndex
            }
            if endScalar == nil && clampedEnd <= utf16Offset {
                endScalar = scalarIndex
            } else if endScalar == nil && clampedEnd < nextUTF16 {
                // Mid-surrogate: snap to the end of this scalar.
                endScalar = scalarIndex + 1
            }
            utf16Offset = nextUTF16
            scalarIndex += 1
        }

        return (beginScalar ?? totalScalars, endScalar ?? totalScalars)
    }

    public static func viewCaretRect(
        fromGuestPixelRect rect: (x: Int, y: Int, width: Int, height: Int),
        scale: CGFloat,
        viewSize: CGSize
    ) -> CGRect? {
        guard rect.height > 0, scale > 0, viewSize.width > 0, viewSize.height > 0 else { return nil }
        let lw = min(max(2, CGFloat(rect.width) / scale), viewSize.width)
        let lh = min(max(12, CGFloat(rect.height) / scale), viewSize.height)
        let rawX = CGFloat(rect.x) / scale
        let rawY = viewSize.height - (CGFloat(rect.y + rect.height) / scale)
        let lx = min(max(0, rawX), max(0, viewSize.width - lw))
        let ly = min(max(0, rawY), max(0, viewSize.height - lh))
        return CGRect(x: lx, y: ly, width: lw, height: lh)
    }

    /// Toast for a failed `ime_commit`; nil while input is paused or the guest is not ready (nothing to tell the user).
    public static func commitErrorToast(for errorMessage: String) -> String? {
        if errorMessage == "账号操作期间暂停发送输入" || errorMessage == "账号环境尚未就绪" { return nil }
        return "输入失败：\(errorMessage)"
    }
}

/// Preserves causal order between async text commits (`ime_commit`) and HID key events.
public struct GuestInputQueue<Event> {
    public enum Action {
        case commit(String)
        case hidKeyDown(Event)
        case hidKeyUp(Event)
    }

    public let maxPasteBytes: Int
    private var inFlightCommit = false
    private var pending: [Action] = []

    public init(maxPasteBytes: Int = GuestProtocol.pasteMax) {
        self.maxPasteBytes = max(1, maxPasteBytes)
    }

    public mutating func enqueueCommit(_ text: String) -> [Action] {
        guard !text.isEmpty else { return [] }
        for chunk in splitUTF8(text, maxBytes: maxPasteBytes) {
            if case .commit(let existing)? = pending.last,
               existing.utf8.count + chunk.utf8.count <= maxPasteBytes {
                pending[pending.count - 1] = .commit(existing + chunk)
            } else {
                pending.append(.commit(chunk))
            }
        }
        return drainReady()
    }

    public mutating func enqueueHIDKeyDown(_ event: Event) -> [Action] {
        pending.append(.hidKeyDown(event))
        return drainReady()
    }

    public mutating func enqueueHIDKeyUp(_ event: Event) -> [Action] {
        pending.append(.hidKeyUp(event))
        return drainReady()
    }

    public mutating func commitDidFinish() -> [Action] {
        inFlightCommit = false
        return drainReady()
    }

    public mutating func reset() {
        inFlightCommit = false
        pending.removeAll()
    }

    private mutating func drainReady() -> [Action] {
        guard !inFlightCommit else { return [] }
        var ready: [Action] = []
        while !pending.isEmpty {
            let next = pending.removeFirst()
            ready.append(next)
            if case .commit = next {
                inFlightCommit = true
                break
            }
        }
        return ready
    }

    private func splitUTF8(_ text: String, maxBytes: Int) -> [String] {
        guard text.utf8.count > maxBytes else { return [text] }
        var chunks: [String] = []
        var current = ""
        var currentBytes = 0

        for ch in text {
            let chBytes = ch.utf8.count
            if chBytes > maxBytes {
                if !current.isEmpty {
                    chunks.append(current)
                    current = ""
                    currentBytes = 0
                }
                for scalar in ch.unicodeScalars {
                    let s = String(scalar)
                    let sBytes = s.utf8.count
                    if currentBytes + sBytes > maxBytes && !current.isEmpty {
                        chunks.append(current)
                        current = ""
                        currentBytes = 0
                    }
                    current += s
                    currentBytes += sBytes
                }
                continue
            }
            if currentBytes + chBytes > maxBytes && !current.isEmpty {
                chunks.append(current)
                current = ""
                currentBytes = 0
            }
            current.append(ch)
            currentBytes += chBytes
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }
}

extension GuestInputQueue.Action: Equatable where Event: Equatable {}
extension GuestInputQueue.Action: Sendable where Event: Sendable {}

import Foundation

/// A streaming filter for terminal output. Hold complete control sequences before releasing any
/// prefix, so a denied sequence cannot reach the renderer across frame or local write boundaries.
public struct TerminalEscapeFilter: Sendable {
    private enum State { case text, escape, csi, osc, dcs, string }
    private static let limit = 64 * 1024
    private static let modes = [47, 1000, 1002, 1003, 1004, 1006, 1016, 1047, 1049, 2004, 2026]
    private var state = State.text
    private var held: [UInt8] = []
    private var escaped = false
    private var discard = false
    private var utf8Remaining = 0
    private var decModes: Set<Int> = []
    private var keyboardDepth = 0
    private var modifyOtherKeys = false

    public init() {}

    public mutating func feed(_ chunk: Data) -> Data {
        var output = Data(capacity: chunk.count)
        for byte in chunk {
            let continuation = utf8Remaining > 0 && (0x80...0xBF).contains(byte)
            if continuation {
                utf8Remaining -= 1
            } else {
                switch byte {
                case 0xC2...0xDF: utf8Remaining = 1
                case 0xE0...0xEF: utf8Remaining = 2
                case 0xF0...0xF4: utf8Remaining = 3
                default: utf8Remaining = 0
                }
            }

            switch state {
            case .text:
                switch continuation ? 0 : byte {
                case 0x1B: start(.escape, byte)
                case 0x9B: start(.csi, byte)
                case 0x9D: start(.osc, byte)
                case 0x90: start(.dcs, byte)
                case 0x98, 0x9E, 0x9F: start(.string, byte)
                case 0x9C: break // Out-of-string ST has no display effect.
                default: output.append(byte)
                }
            case .escape, .csi:
                if byte == 0x1B { start(.escape, byte); continue }
                if byte == 0x18 || byte == 0x1A { clear(); continue }
                if state == .escape && (byte < 0x20 || byte == 0x7F) { continue }
                // A nested C1 introducer or a non-ECMA-48 byte cannot be safely replayed as
                // part of CSI. Discard its prefix before processing the new sequence.
                if byte >= 0x80 {
                    clear()
                    if !continuation {
                        switch byte {
                        case 0x9B: start(.csi, byte)
                        case 0x9D: start(.osc, byte)
                        case 0x90: start(.dcs, byte)
                        case 0x98, 0x9E, 0x9F: start(.string, byte)
                        case 0x9C: break
                        default: output.append(byte)
                        }
                    } else { output.append(byte) }
                    continue
                }
                record(byte)
                if state == .escape, held.count == 2 {
                    switch byte {
                    case 0x5B: state = .csi; continue
                    case 0x5D: state = .osc; continue
                    case 0x50: state = .dcs; continue
                    case 0x58, 0x5E, 0x5F: state = .string; continue
                    case 0x5C: clear(); continue
                    default: break
                    }
                }
                let finalRange = state == .escape ? 0x30...0x7E : 0x40...0x7E
                if finalRange.contains(Int(byte)) {
                    if !discard {
                        if state == .csi { output.append(contentsOf: finishCSI()) }
                        else {
                            if held == [0x1B, 0x63] { clearModes() } // RIS
                            output.append(contentsOf: held)
                        }
                    }
                    clear()
                }
            case .osc, .dcs, .string:
                if byte == 0x18 || byte == 0x1A { clear(); continue }
                if escaped {
                    if byte == 0x5C {
                        record(byte)
                        finishString(&output, terminator: 2)
                        continue
                    }
                    // tmux doubles ESC inside DCS. Never pass an encapsulated control sequence.
                    discard = true
                    if state == .dcs && byte == 0x1B {
                        escaped = false
                        continue
                    }
                }
                if !continuation, byte == 0x9C || (state == .osc && byte == 0x07) {
                    record(byte)
                    finishString(&output, terminator: 1)
                    continue
                }
                if !continuation, [0x90, 0x98, 0x9B, 0x9D, 0x9E, 0x9F].contains(byte) { discard = true }
                record(byte)
                escaped = byte == 0x1B
            }
        }
        return output
    }

    private mutating func start(_ next: State, _ byte: UInt8) {
        clear()
        state = next
        held.append(byte)
    }

    private mutating func record(_ byte: UInt8) {
        guard !discard else { return }
        guard held.count < Self.limit else {
            held.removeAll(keepingCapacity: true)
            discard = true
            return
        }
        held.append(byte)
    }

    private mutating func clear() {
        state = .text
        held.removeAll(keepingCapacity: true)
        escaped = false
        discard = false
    }

    private mutating func finishString(_ output: inout Data, terminator: Int) {
        defer { clear() }
        guard !discard else { return }
        let payload = held.dropFirst(held.first == 0x1B ? 2 : 1).dropLast(terminator)
        if state == .osc {
            // Terminals can parse decimal selectors with leading zeroes and ignore C0 controls.
            let selector = payload.prefix { $0 != 0x3B }.filter { $0 >= 0x20 && $0 != 0x7F }
            let token = String(decoding: selector, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if let number = Int(token), [52, 5522, 1337].contains(number) { return }
        }
        if state == .dcs, payload.lazy.filter({ $0 >= 0x20 && $0 != 0x7F }).starts(with: "tmux;".utf8) { return }
        output.append(contentsOf: held)
    }

    private mutating func finishCSI() -> [UInt8] {
        let prefixLength = held.first == 0x1B ? 2 : 1
        let final = held.last
        // C0 controls embedded in CSI do not alter its parameters.
        let body = held.dropFirst(prefixLength).dropLast().filter { $0 >= 0x20 && $0 != 0x7F }
        let text = String(decoding: body, as: UTF8.self)
        let parameters = text.dropFirst().split(separator: ";", omittingEmptySubsequences: false)
        if text.first == "?", final == 0x68 || final == 0x6C {
            let remaining = parameters.filter { field in
                field.split(separator: ":", omittingEmptySubsequences: false).first.flatMap { Int($0) } != 5522
            }
            for mode in remaining.compactMap({ Int($0) }) where Self.modes.contains(mode) {
                if final == 0x68 { decModes.insert(mode) } else { decModes.remove(mode) }
            }
            if remaining.count != parameters.count {
                guard !remaining.isEmpty else { return [] }
                return Array(held.prefix(prefixLength)) + Array(("?" + remaining.joined(separator: ";")).utf8) + [final!]
            }
        }
        if final == 0x75 {
            if text.first == ">", let first = parameters.first, UInt64(first) != nil {
                keyboardDepth = min(keyboardDepth + 1, 16)
            } else if text.first == "<", parameters.count <= 1 {
                let digits = text.dropFirst()
                if digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }) {
                    keyboardDepth -= min(keyboardDepth, max(1, Int(digits) ?? (digits.isEmpty ? 1 : 16)))
                }
            }
        }
        if final == 0x6D, text.first == ">", parameters.first == "4", parameters.count <= 2 {
            modifyOtherKeys = parameters.dropFirst().first.flatMap { UInt64($0) }.map { $0 > 0 } ?? false
        }
        return held
    }

    private mutating func clearModes() {
        decModes.removeAll()
        keyboardDepth = 0
        modifyOtherKeys = false
    }

    /// The caller invokes this only after activating raw mode. Apply the same parser to successfully
    /// written bytes so a closure queued behind a full local pipe cannot erase a delivered opening.
    public func resetSequence() -> Data {
        var reset = state == .text ? "" : "\u{18}"
        for mode in [2026, 47, 1047, 1049, 1000, 1002, 1003, 1006, 1016, 2004, 1004] where decModes.contains(mode) {
            reset += "\u{1b}[?\(mode)l"
        }
        if keyboardDepth > 0 { reset += "\u{1b}[<\(keyboardDepth)u" }
        if modifyOtherKeys { reset += "\u{1b}[>4;0m" }
        reset += "\u{1b}[0m\u{1b}[?25h"
        return Data(reset.utf8)
    }
}

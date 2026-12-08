import Foundation

/// Detects terminal key encodings in a byte stream. The bracket markers are tracked even if a
/// partial CSI has already been forwarded on the escape-key deadline.
struct CtrlVScanner {
    private static let escape: UInt8 = 0x1B
    private static let pasteStart = Array("\u{1b}[200~".utf8)
    private static let pasteEnd = Array("\u{1b}[201~".utf8)
    private var escapeBytes = Data()
    private var bracketMatch = 0
    private var inBracketedPaste = false

    var hasPartialEscape: Bool { !escapeBytes.isEmpty }

    /// Appends input preceding the first gesture, leaving any subsequent bytes in `input`.
    mutating func scan(_ input: inout Data, forwarding output: inout Data) -> Data? {
        for (index, byte) in input.enumerated() {
            if let gesture = scan(byte, forwarding: &output) {
                input.removeFirst(index + 1)
                return gesture
            }
        }
        input.removeAll(keepingCapacity: true)
        return nil
    }

    mutating func flushEscape(forwarding output: inout Data) {
        guard !escapeBytes.isEmpty else { return }
        output.append(escapeBytes)
        escapeBytes.removeAll(keepingCapacity: true)
    }

    private mutating func scan(_ byte: UInt8, forwarding output: inout Data) -> Data? {
        let wasInPaste = inBracketedPaste
        trackBracket(byte)
        if wasInPaste {
            output.append(byte)
            return nil
        }

        if escapeBytes.count == 1, byte == 0x5B {
            escapeBytes.append(byte)
            return nil
        }
        if escapeBytes.count >= 2 {
            if (0x40...0x7E).contains(byte) {
                escapeBytes.append(byte)
                if Self.isCtrlV(escapeBytes) {
                    let gesture = escapeBytes
                    escapeBytes.removeAll(keepingCapacity: true)
                    return gesture
                }
                flushEscape(forwarding: &output)
                return nil
            }
            if escapeBytes.count < 64, (0x20...0x3F).contains(byte) {
                escapeBytes.append(byte)
                return nil
            }
        }

        flushEscape(forwarding: &output)
        switch byte {
        case Self.escape: escapeBytes.append(byte)
        case 0x16: return Data([byte])
        default: output.append(byte)
        }
        return nil
    }

    private mutating func trackBracket(_ byte: UInt8) {
        let marker = inBracketedPaste ? Self.pasteEnd : Self.pasteStart
        if byte == marker[bracketMatch] {
            bracketMatch += 1
            if bracketMatch == marker.count {
                inBracketedPaste.toggle()
                bracketMatch = 0
            }
        } else {
            bracketMatch = byte == Self.escape ? 1 : 0
        }
    }

    private static func isCtrlV(_ bytes: Data) -> Bool {
        if bytes.elementsEqual("\u{1b}[27;5;118~".utf8) { return true }
        guard bytes.last == 0x75 else { return false } // Kitty CSI-u
        let fields = bytes.dropFirst(2).dropLast().split(separator: 0x3B, omittingEmptySubsequences: false)
        guard fields.count == 2, let key = fields.first, let modifier = fields.last else { return false }
        let keyParts = key.split(separator: 0x3A, omittingEmptySubsequences: false)
        guard (1...3).contains(keyParts.count), keyParts.first?.elementsEqual("118".utf8) == true,
              keyParts.dropFirst().allSatisfy({ $0.allSatisfy { (48...57).contains($0) } }) else { return false }
        return ["5", "5:1", "5:2"].contains { modifier.elementsEqual($0.utf8) }
    }
}

import Foundation

/// Account slug: `^[a-z0-9][a-z0-9-]{0,31}$`.
public struct AccountID: Hashable, Codable, Sendable, CustomStringConvertible, Comparable {
    public let rawValue: String

    public init?(_ raw: String) {
        guard AccountID.isValid(raw) else { return nil }
        rawValue = raw
    }

    public static func isValid(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard (1...32).contains(bytes.count) else { return false }
        func ok(_ b: UInt8, dash: Bool) -> Bool {
            (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || (dash && b == 0x2D)
        }
        return ok(bytes[0], dash: false) && bytes.dropFirst().allSatisfy { ok($0, dash: true) }
    }

    /// Derives a valid slug from a display name, or nil if nothing usable remains.
    public static func slug(from name: String) -> AccountID? {
        var out = ""
        for scalar in name.lowercased().unicodeScalars {
            if (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") {
                out.unicodeScalars.append(scalar)
            } else if !out.isEmpty, out.last != "-" {
                out.append("-")
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return AccountID(String(out.prefix(32)).trimmingCharacters(in: CharacterSet(charactersIn: "-")))
    }

    /// The ID for a new account named `displayName` (any language): the name transliterated to Latin
    /// (「工作号」 → `gong-zuo-hao`), deduplicated against `taken` (`-2`, `-3`, …); `account-N` when
    /// nothing usable remains (emoji, empty).
    public static func make(forDisplayName displayName: String, taken: Set<String>) -> AccountID {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let latin = trimmed.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? trimmed
        if let base = slug(from: latin) ?? slug(from: trimmed) {
            if !taken.contains(base.rawValue) { return base }
            for n in 2...999 {
                let suffix = "-\(n)"
                var head = String(base.rawValue.prefix(32 - suffix.count))
                while head.hasSuffix("-") { head.removeLast() }
                if let id = AccountID(head + suffix), !taken.contains(id.rawValue) { return id }
            }
        }
        return fallback(taken: taken)
    }

    /// `account-1`, `account-2`, … — the first one not in `taken`.
    public static func fallback(taken: Set<String>) -> AccountID {
        var n = 1
        while taken.contains("account-\(n)") { n += 1 }
        return AccountID("account-\(n)")!
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard AccountID.isValid(raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid account id \(raw)"))
        }
        rawValue = raw
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    /// The explicit subcommand works even when the ID matches a CLI subcommand.
    public var cliAttachCommand: String { "cch attach \(rawValue)" }

    public var description: String { rawValue }
    public static func < (a: AccountID, b: AccountID) -> Bool { a.rawValue < b.rawValue }
}

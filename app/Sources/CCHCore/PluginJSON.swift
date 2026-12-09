import Foundation

/// JSONDecoder alone accepts duplicate keys, null optionals and integral floats.
public enum PluginJSON {
    public enum Invalid: Error { case document }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data, limit: Int) throws -> T {
        guard data.count <= limit else { throw Invalid.document }
        try rejectDuplicateKeys(data)
        return try JSONDecoder().decode(type, from: data)
    }

    static func rejectDuplicateKeys(_ data: Data, allowNull: Bool = false) throws {
        guard !data.starts(with: [0xef, 0xbb, 0xbf]),
              String(data: data, encoding: .utf8) != nil else { throw Invalid.document }
        var scanner = Scanner(bytes: Array(data), allowNull: allowNull)
        try scanner.value(depth: 0)
        scanner.skipWhitespace()
        guard scanner.offset == data.count else { throw Invalid.document }
    }

    /// Check all keys, including those that the typed keyed container won't expose.
    public static func closed<K: CodingKey & CaseIterable>(_ decoder: Decoder,
                                                           keys: K.Type) throws -> KeyedDecodingContainer<K> {
        let allowed = Set(K.allCases.map(\.stringValue))
        let actual = try decoder.container(keyedBy: AnyKey.self)
        guard actual.allKeys.allSatisfy({ allowed.contains($0.stringValue) }) else { throw Invalid.document }
        return try decoder.container(keyedBy: keys)
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    private struct Scanner {
        let bytes: [UInt8]
        let allowNull: Bool
        var offset = 0

        private var next: UInt8 { offset < bytes.count ? bytes[offset] : 0 }

        mutating func skipWhitespace() {
            while next == 32 || next == 9 || next == 10 || next == 13 { offset += 1 }
        }

        private mutating func take(_ byte: UInt8) -> Bool {
            guard next == byte else { return false }
            offset += 1
            return true
        }

        mutating func value(depth: Int) throws {
            guard depth <= 16 else { throw Invalid.document }
            skipWhitespace()
            switch next {
            case 123: try object(depth: depth)
            case 91: try array(depth: depth)
            case 34: _ = try string()
            case 116: try literal("true")
            case 102: try literal("false")
            case 110 where allowNull: try literal("null")
            case 45, 48...57: try integer()
            default: throw Invalid.document
            }
        }

        private mutating func object(depth: Int) throws {
            offset += 1
            skipWhitespace()
            if take(125) { return }
            var keys = Set<String>()
            repeat {
                skipWhitespace()
                guard keys.insert(try string()).inserted else { throw Invalid.document }
                skipWhitespace()
                guard take(58) else { throw Invalid.document }
                try value(depth: depth + 1)
                skipWhitespace()
            } while take(44)
            guard take(125) else { throw Invalid.document }
        }

        private mutating func array(depth: Int) throws {
            offset += 1
            skipWhitespace()
            if take(93) { return }
            repeat {
                try value(depth: depth + 1)
                skipWhitespace()
            } while take(44)
            guard take(93) else { throw Invalid.document }
        }

        private mutating func string() throws -> String {
            let start = offset
            guard take(34) else { throw Invalid.document }
            while offset < bytes.count {
                if take(34) {
                    return try JSONDecoder().decode(String.self, from: Data(bytes[start..<offset]))
                }
                if take(92) {
                    guard offset < bytes.count else { throw Invalid.document }
                }
                offset += 1
            }
            throw Invalid.document
        }

        private mutating func integer() throws {
            _ = take(45)
            if take(48) { return }
            guard (49...57).contains(next) else { throw Invalid.document }
            while (48...57).contains(next) { offset += 1 }
        }

        private mutating func literal(_ text: String) throws {
            for byte in text.utf8 {
                guard take(byte) else { throw Invalid.document }
            }
        }
    }
}

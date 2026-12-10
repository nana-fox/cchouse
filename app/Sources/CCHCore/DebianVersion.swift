import Foundation

/// Debian Policy §5.6.12. Keep the original spelling for package identity.
public struct DebianVersion: Comparable, Sendable {
    public let rawValue: String
    private let epoch: Int32
    private let upstream: [UInt8]
    private let revision: [UInt8]

    public init?(_ rawValue: String) {
        guard (1...128).contains(rawValue.utf8.count),
              let match = rawValue.wholeMatch(of: #/(?:(?<epoch>[0-9]+):)?(?<body>[0-9][A-Za-z0-9.+:~\-]*)/#)
        else { return nil }

        let body = match.body
        let hyphen = body.lastIndex(of: "-")
        let upstream = hyphen.map { body[..<$0] } ?? body
        let revision = hyphen.map { body[body.index(after: $0)...] } ?? "0"
        let epochDigits = (match.epoch ?? "0").drop(while: { $0 == "0" })
        guard (match.epoch != nil || !upstream.contains(":")),
              let epoch = Int32(epochDigits.isEmpty ? "0" : epochDigits),
              revision.wholeMatch(of: #/[A-Za-z0-9.+~]+/#) != nil else { return nil }

        self.rawValue = rawValue
        self.epoch = epoch
        self.upstream = Array(upstream.utf8)
        self.revision = Array(revision.utf8)
    }

    public static func == (left: Self, right: Self) -> Bool { compare(left, right) == 0 }
    public static func < (left: Self, right: Self) -> Bool { compare(left, right) < 0 }

    private static func compare(_ left: Self, _ right: Self) -> Int {
        if left.epoch != right.epoch { return left.epoch < right.epoch ? -1 : 1 }
        let upstream = comparePart(left.upstream, right.upstream)
        return upstream == 0 ? comparePart(left.revision, right.revision) : upstream
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }

    private static func order(_ byte: UInt8) -> Int {
        switch byte {
        case 126: return -1
        case 0, 48...57: return 0
        case 65...90, 97...122: return Int(byte)
        default: return Int(byte) + 256
        }
    }

    private static func compareDigits(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>) -> Int {
        if a.count != b.count { return a.count < b.count ? -1 : 1 }
        if a.elementsEqual(b) { return 0 }
        return a.lexicographicallyPrecedes(b) ? -1 : 1
    }

    private static func comparePart(_ a: [UInt8], _ b: [UInt8]) -> Int {
        var i = 0
        var j = 0
        while i < a.count || j < b.count {
            while (i < a.count && !isDigit(a[i])) || (j < b.count && !isDigit(b[j])) {
                let left = order(i < a.count ? a[i] : 0)
                let right = order(j < b.count ? b[j] : 0)
                if left != right { return left < right ? -1 : 1 }
                i += 1
                j += 1
            }
            while i < a.count, a[i] == 48 { i += 1 }
            while j < b.count, b[j] == 48 { j += 1 }
            let startI = i
            let startJ = j
            while i < a.count, isDigit(a[i]) { i += 1 }
            while j < b.count, isDigit(b[j]) { j += 1 }
            let result = compareDigits(a[startI..<i], b[startJ..<j])
            if result != 0 { return result }
        }
        return 0
    }
}

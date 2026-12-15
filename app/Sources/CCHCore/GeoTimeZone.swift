import Foundation

/// IANA timezone allowlist validation and anti-host-leak resolution policy (#453).
public enum GeoTimeZone {
    public static let fallback = "Etc/UTC"
    public static let maxLength = 64
    private static let maxSegmentLength = 32
    private static let maxSegments = 3

    /// Strict ASCII IANA allowlist matching `cch-nethelper` and `cch-guestd`:
    /// `^[A-Z][A-Za-z0-9_+-]{0,31}(/[A-Za-z][A-Za-z0-9_+-]{0,31}){0,2}$`, 1..=64 ASCII bytes.
    public static func isValidIANA(_ value: String) -> Bool {
        let utf8 = Array(value.utf8)
        guard !utf8.isEmpty, utf8.count <= maxLength else { return false }
        let segments = utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard (1...maxSegments).contains(segments.count) else { return false }
        for (idx, segment) in segments.enumerated() {
            guard !segment.isEmpty, segment.count <= maxSegmentLength else { return false }
            let first = segment[segment.startIndex]
            let validFirst = idx == 0 ? isASCIIUpper(first) : isASCIIAlpha(first)
            guard validFirst else { return false }
            for byte in segment.dropFirst() {
                guard isASCIIAlnum(byte)
                    || byte == UInt8(ascii: "_")
                    || byte == UInt8(ascii: "+")
                    || byte == UInt8(ascii: "-") else {
                    return false
                }
            }
        }
        return true
    }

    public static func validated(_ value: String?) -> String? {
        guard let value, isValidIANA(value) else { return nil }
        return value
    }

    /// Resolves the guest IANA timezone while enforcing the anti-host-leak invariant:
    /// - `fixed_node`: NEVER reads or falls back to the macOS host timezone.
    ///   Order: valid `liveProbeTimezone` -> valid `persistedProbeTimezone` -> `"Etc/UTC"`.
    /// - `host_direct` / `offline`: follows the validated macOS host timezone, falling back to `"Etc/UTC"`.
    public static func resolve(mode: NetworkMode,
                               liveProbeTimezone: String?,
                               persistedProbeTimezone: String?,
                               hostTimezone: @autoclosure () -> String?) -> String {
        switch mode {
        case .fixedNode:
            if let live = validated(liveProbeTimezone) { return live }
            if let persisted = validated(persistedProbeTimezone) { return persisted }
            return fallback
        case .hostDirect, .offline:
            return validated(hostTimezone()) ?? fallback
        }
    }

    private static func isASCIIUpper(_ b: UInt8) -> Bool { (65...90).contains(b) }
    private static func isASCIIAlpha(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) }
    private static func isASCIIAlnum(_ b: UInt8) -> Bool { isASCIIAlpha(b) || (48...57).contains(b) }
}

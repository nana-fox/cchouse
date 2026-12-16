import Foundation

public enum ExitRiskSeverity: String, Codable, Equatable, Hashable, Comparable, Sendable {
    case high
    case medium

    private var sortOrder: Int {
        switch self {
        case .high: return 0
        case .medium: return 1
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.sortOrder < rhs.sortOrder
    }
}

public enum ExitRiskKind: String, Codable, Equatable, Hashable, Sendable {
    case flaggedIP = "flagged_ip"
    case unsupportedRegion = "unsupported_region"
    case datacenterISP = "datacenter_isp"
}

public struct ExitRiskAdvisory: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let kind: ExitRiskKind
    public let severity: ExitRiskSeverity
    public let message: String

    public var id: ExitRiskKind { kind }

    public init(kind: ExitRiskKind, severity: ExitRiskSeverity, message: String) {
        self.kind = kind
        self.severity = severity
        self.message = message
    }
}

/// Evaluates exit IP risk advisories purely from `ProxyProbe.Result` and local `FlaggedExitStore` history
/// with zero extra network requests. Advisories are informational / warning-only and never hard-block users.
public enum ExitRiskAdvisor {
    /// Restricted ISO-3166-1 alpha-2 country/region codes commonly unsupported by major AI services.
    public static let restrictedCountryCodes: Set<String> = [
        "CN", "HK", "MO", "RU", "BY", "IR", "KP", "SY", "CU",
    ]

    /// Conservative lowercase keyword list for major cloud / VPS / datacenter ISPs.
    public static let datacenterISPKeywords: [String] = [
        "amazon",
        "aws",
        "google cloud",
        "google llc",
        "digitalocean",
        "vultr",
        "choopa",
        "linode",
        "akamai connected cloud",
        "hetzner",
        "ovh",
        "bandwagon",
        "it7",
        "dmit",
        "alibaba",
        "aliyun",
        "tencent",
        "huawei cloud",
        "oracle cloud",
        "microsoft corporation",
        "microsoft azure",
        "contabo",
        "racknerd",
        "hostinger",
        "buyvm",
        "frantech",
    ]

    /// Short keywords that require both leading and trailing word boundaries to prevent substring false positives
    /// (e.g. "Dawson" must not match "aws").
    private static let strictWordBoundaryKeywords: Set<String> = ["aws"]

    /// Evaluates all applicable risk advisories in priority order:
    /// 1. Flagged exit IP history (`.high`)
    /// 2. Unsupported region (`.high`)
    /// 3. Datacenter / VPS ISP (`.medium`)
    public static func evaluate(
        probe: ProxyProbe.Result,
        flaggedRecord: FlaggedExitRecord? = nil,
        timeZone: TimeZone = .current
    ) -> [ExitRiskAdvisory] {
        var advisories: [ExitRiskAdvisory] = []
        if let flagged = flaggedIPAdvisory(flaggedRecord, timeZone: timeZone) {
            advisories.append(flagged)
        }
        if let region = unsupportedRegionAdvisory(countryCode: probe.countryCode) {
            advisories.append(region)
        }
        if let isp = datacenterISPAdvisory(isp: probe.isp) {
            advisories.append(isp)
        }
        return advisories
    }

    public static func evaluate(
        probe: ProxyProbe.Result,
        store: FlaggedExitStore?,
        timeZone: TimeZone = .current
    ) -> [ExitRiskAdvisory] {
        evaluate(probe: probe, flaggedRecord: store?.record(for: probe.ip), timeZone: timeZone)
    }

    public static func flaggedIPAdvisory(
        _ record: FlaggedExitRecord?,
        timeZone: TimeZone = .current
    ) -> ExitRiskAdvisory? {
        guard let record else { return nil }
        let dateText = formatDate(record.flaggedAt, timeZone: timeZone)
        return ExitRiskAdvisory(
            kind: .flaggedIP,
            severity: .high,
            message: "该出口 IP 曾被标记为「\(record.reason.shortLabel)」（\(dateText)），继续复用可能触发关联风控。"
        )
    }

    public static func unsupportedRegionAdvisory(countryCode: String?) -> ExitRiskAdvisory? {
        guard let raw = countryCode?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let cc = raw.uppercased()
        guard restrictedCountryCodes.contains(cc) else { return nil }
        return ExitRiskAdvisory(
            kind: .unsupportedRegion,
            severity: .high,
            message: "当前出口地区（\(cc)）不在常见 AI 服务支持范围内，直连可能受限或触发验证。"
        )
    }

    public static func datacenterISPAdvisory(isp: String?) -> ExitRiskAdvisory? {
        guard let trimmed = isp?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        guard matchesDatacenterISP(trimmed) else { return nil }
        return ExitRiskAdvisory(
            kind: .datacenterISP,
            severity: .medium,
            message: "当前出口识别为常见机房网络（\(trimmed)），直连风险较高，建议仅用作前置中转。"
        )
    }

    public static func matchesDatacenterISP(_ isp: String) -> Bool {
        let normalized = normalizeISP(isp)
        guard !normalized.isEmpty else { return false }
        for keyword in datacenterISPKeywords {
            if matchesKeyword(keyword, in: normalized, requireTrailingBoundary: strictWordBoundaryKeywords.contains(keyword)) {
                return true
            }
        }
        return false
    }

    private static func normalizeISP(_ raw: String) -> String {
        raw.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func isWordChar(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 48 && scalar.value <= 57) // 0-9
            || (scalar.value >= 97 && scalar.value <= 122) // a-z
    }

    private static func matchesKeyword(_ keyword: String, in text: String, requireTrailingBoundary: Bool) -> Bool {
        var searchStart = text.startIndex
        while let range = text.range(of: keyword, range: searchStart..<text.endIndex) {
            let leadingOK: Bool
            if range.lowerBound == text.startIndex {
                leadingOK = true
            } else {
                let before = text.unicodeScalars.index(before: range.lowerBound)
                leadingOK = !isWordChar(text.unicodeScalars[before])
            }
            let trailingOK: Bool
            if !requireTrailingBoundary || range.upperBound == text.endIndex {
                trailingOK = true
            } else {
                trailingOK = !isWordChar(text.unicodeScalars[range.upperBound])
            }
            if leadingOK && trailingOK {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func formatDate(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

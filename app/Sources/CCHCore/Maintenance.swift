import Foundation

/// App release versions (`0.1.1`, `v0.2.0-beta`) as published on GitHub Releases.
public struct ReleaseVersion: Comparable, Sendable, CustomStringConvertible {
    public let numbers: [Int]
    /// `beta`, `rc.1`…; nil for a final release (which sorts above its pre-releases).
    public let prerelease: String?

    /// Accepts an optional leading `v`; nil for anything that is not `N(.N)*(-tag)?`.
    public init?(_ raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        let parts = s.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let core = parts.first, !core.isEmpty else { return nil }
        var nums: [Int] = []
        for p in core.split(separator: ".", omittingEmptySubsequences: false) {
            guard !p.isEmpty, p.allSatisfy(\.isASCII), let n = Int(p), n >= 0 else { return nil }
            nums.append(n)
        }
        numbers = nums
        prerelease = parts.count > 1 ? (parts[1].isEmpty ? nil : String(parts[1])) : nil
    }

    public var description: String { numbers.map(String.init).joined(separator: ".") + (prerelease.map { "-\($0)" } ?? "") }

    public static func < (a: ReleaseVersion, b: ReleaseVersion) -> Bool {
        for i in 0..<max(a.numbers.count, b.numbers.count) {
            let x = i < a.numbers.count ? a.numbers[i] : 0, y = i < b.numbers.count ? b.numbers[i] : 0
            if x != y { return x < y }
        }
        switch (a.prerelease, b.prerelease) {
        case (nil, nil), (nil, _?): return false
        case (_?, nil): return true
        case let (p?, q?): return p.compare(q, options: .numeric) == .orderedAscending
        }
    }

    public static func == (a: ReleaseVersion, b: ReleaseVersion) -> Bool { !(a < b) && !(b < a) }
}

/// When an existing account should be offered 「升级环境（保留登录态）」.
public enum BaseUpgradePolicy {
    /// The installed base's identity (`manifest.json`: `version` `13.YYYYMMDD.HHMM`, `built_at`).
    public struct Base: Equatable, Sendable {
        public var version: String?
        public var builtAt: Date?
        public var capabilities: Set<GuestCapability>
        public var diskSHA256: String?
        public var efiSHA256: String?

        public init(version: String?, builtAt: Date?, capabilities: Set<GuestCapability>,
                    diskSHA256: String? = nil, efiSHA256: String? = nil) {
            self.version = version; self.builtAt = builtAt; self.capabilities = capabilities
            self.diskSHA256 = diskSHA256
            self.efiSHA256 = efiSHA256
        }

        public init(manifest data: Data?) {
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            version = obj?["version"] as? String
            builtAt = (obj?["built_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
            capabilities = BaseManifest.capabilities(data)
            diskSHA256 = BaseManifest.diskSHA256(in: obj)
            let efi = obj?["efi"] as? [String: Any]
            efiSHA256 = (efi?["sha256"] as? String).flatMap(BaseManifest.normalizeSHA256)
        }
    }

    /// The base is newer than the account's disk:
    /// - it declares capabilities the account's disk lacks; or
    /// - both base versions are known and the installed one is greater; or
    /// - the account predates `base_version` tracking and the base was built after the account was created.
    public static func isAvailable(account: AccountConfig, base: Base) -> Bool {
        if let disk = account.baseDiskSHA256.flatMap(BaseManifest.normalizeSHA256), disk == base.diskSHA256 { return false }
        let capabilities = BaseManifest.clonedCapabilities(account.guestCapabilities, diskHash: account.baseDiskSHA256,
                                                          version: account.baseVersion)
        if !base.capabilities.isSubset(of: capabilities) { return true }
        guard let current = base.version else { return false }
        if let mine = account.baseVersion { return current.compare(mine, options: .numeric) == .orderedDescending }
        if let built = base.builtAt { return built > account.createdAt }
        return false
    }
}

/// 「有新版运行环境」: does the runtime environment built into this app (Info.plist `CCHBaseURL` /
/// `CCHBaseSHA256` / optional `CCHBaseVersion`) differ from the installed one?
public enum BaseFreshness {
    /// The installed base against the official one. The version decides whether and which way to update;
    /// the archive digest only says whether the two are the same.
    public enum Status: Equatable, Sendable {
        /// Same archive, same version, or nothing certain to report.
        case current
        /// The official version is greater than the installed one: 「有新版运行环境」.
        case updateAvailable
        /// The installed version is greater than the official one.
        case installedNewer
        /// Archives differ, but the versions are equal or one is unknown: a different source, not an update.
        case differentSource
    }

    /// - installedArchiveSHA: recorded at install time (`base/.archive-sha256`); nil for folder imports
    ///   and bases installed before v0.1.2.
    public static func status(officialSHA256: String?, officialVersion: String?,
                              installedArchiveSHA256: String?, installedVersion: String?) -> Status {
        guard let official = officialSHA256.flatMap(BaseManifest.normalizeSHA256) else { return .current }
        let installed = installedArchiveSHA256.flatMap(BaseManifest.normalizeSHA256)
        if installed == official { return .current }
        let differs = installed != nil
        guard let want = officialVersion, !want.isEmpty, let have = installedVersion, !have.isEmpty else {
            return differs ? .differentSource : .current
        }
        switch want.compare(have, options: .numeric) {
        case .orderedDescending: return .updateAvailable
        case .orderedAscending: return .installedNewer
        case .orderedSame: return differs ? .differentSource : .current
        }
    }

    /// True only for `.updateAvailable`: a certain, greater official version.
    public static func officialUpdateAvailable(officialSHA256: String?, officialVersion: String?,
                                               installedArchiveSHA256: String?, installedVersion: String?) -> Bool {
        status(officialSHA256: officialSHA256, officialVersion: officialVersion,
               installedArchiveSHA256: installedArchiveSHA256, installedVersion: installedVersion) == .updateAvailable
    }
}

/// Scrubs free text (logs, error strings, routing tables) for the diagnostics bundle: proxy links,
/// credentials-looking tokens, e-mails, home paths and public IP addresses never survive.
public struct Redactor: Sendable {
    /// Extra literal strings to remove (the login name, the home directory).
    public var literals: [String]

    public init(literals: [String] = []) {
        self.literals = literals.filter { $0.count >= 3 }.sorted { $0.count > $1.count }
    }

    /// Current user's home and login name.
    public static var forCurrentUser: Redactor {
        Redactor(literals: [NSHomeDirectory(), NSUserName(), NSFullUserName()])
    }

    static let schemes = "vless|vmess|trojan|ss|ssr|socks|socks4|socks4a|socks5|socks5h|hysteria|hysteria2|hy2|tuic|wireguard|wg|anytls|naive\\+https"

    private static let rules: [(NSRegularExpression, String)] = {
        func r(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: [.caseInsensitive]) }
        return [
            // Proxy links (whole token, whatever the encoding of the rest).
            (r("\\b(?:\(schemes))://[^\\s\"'<>]*"), "<redacted-uri>"),
            // Any other URL carrying userinfo (`https://user:pass@host`).
            (r("\\b[a-z][a-z0-9+.-]*://[^\\s/@\"'<>]*@[^\\s\"'<>]*"), "<redacted-uri>"),
            (r("[a-z0-9._%+-]+@[a-z0-9.-]+\\.[a-z]{2,}"), "<email>"),
            (r("/Users/[^/\\s\"']+"), "/Users/<user>"),
            (r("/home/(?!claude\\b)[^/\\s\"']+"), "/home/<user>"),
            (r("\\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\b"), "<uuid>"),
            // key=value / "key": "value" credentials.
            (r("(\\b(?:password|passwd|pass|pwd|token|secret|key|pbk|sid|auth|psk)\"?\\s*[=:]\\s*\"?)[^\\s\"&,;]+"), "$1<secret>"),
        ]
    }()

    private static let longToken = try! NSRegularExpression(pattern: "[A-Za-z0-9+/_=-]{32,}")
    private static let ipv4 = try! NSRegularExpression(pattern: "(?<![\\d.])(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})(?![\\d.]*\\d)")
    private static let ipv6 = try! NSRegularExpression(pattern: "(?<![\\w:.])(?:[0-9a-f]{0,4}:){2,7}[0-9a-f]{0,4}(?:%\\w+)?(?![\\w:])", options: [.caseInsensitive])

    public func redact(_ text: String) -> String {
        var s = text
        for lit in literals { s = s.replacingOccurrences(of: lit, with: lit.hasPrefix("/") ? "~" : "<user>") }
        for (re, tpl) in Self.rules {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: tpl)
        }
        s = Self.replace(Self.longToken, in: s) { m in
            // SHA-256 digests (manifest, archive) are public facts, not secrets.
            m.count == 64 && m.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) ? m : "<secret>"
        }
        s = Self.replace(Self.ipv4, in: s) { Self.keepsIPv4($0) ? $0 : "<公网IP>" }
        s = Self.replace(Self.ipv6, in: s) { m in
            let colons = m.filter { $0 == ":" }.count
            guard m.contains("::") || colons >= 4 else { return m } // times like 12:30:45
            let l = m.lowercased()
            return l == "::1" || l == "::" || l.hasPrefix("fe80:") ? m : "<IPv6>"
        }
        return s
    }

    /// Private, loopback, link-local, CGNAT, unspecified and netmask-shaped addresses are kept;
    /// everything else (including RFC 5737 documentation ranges) counts as public and is masked.
    public static func keepsIPv4(_ s: String) -> Bool {
        let o = s.split(separator: ".").compactMap { Int($0) }
        guard o.count == 4, o.allSatisfy({ (0...255).contains($0) }) else { return true } // not an address
        switch (o[0], o[1]) {
        case (10, _), (127, _), (0, _), (192, 168), (169, 254): return true
        case (172, 16...31), (100, 64...127): return true
        default: break
        }
        let bits = o.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return bits != 0 && (~bits &+ 1) & ~bits == 0 // contiguous leading ones: 255.255.255.0 …
    }

    private static func replace(_ re: NSRegularExpression, in s: String, _ f: (String) -> String) -> String {
        let ns = s as NSString
        var out = "", last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += f(ns.substring(with: m.range))
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }
}

/// Fixed vocabularies for the diagnostics bundle: free text (error messages, the guest's plan string,
/// the manifest) is never copied, only mapped onto these codes / validated fields.
public enum DiagnosticFields {
    /// A stable category for an account's last error; the message itself (paths, names, hosts) is dropped.
    public static func errorCode(_ message: String?) -> String? {
        guard let m = message?.lowercased(), !m.isEmpty else { return nil }
        let table: [(String, [String])] = [
            ("node_missing", ["没有找到该账号的节点", "节点信息"]),
            ("exit_ip_changed", ["出口 ip", "出口ip", "exit ip"]),
            ("gateway_probe_failed", ["探测", "probe"]),
            ("xray_failed", ["xray"]),
            ("folder_rejected", ["文件夹", "folder"]),
            ("upgrade_failed", ["升级"]),
            ("timeout", ["超时", "timeout", "timed out"]),
            ("tls", ["tls", "证书", "certificate"]),
            ("dns", ["dns", "解析"]),
            ("auth", ["认证", "auth", "密码", "password"]),
            ("network", ["断网", "网络", "network", "connection", "连接"]),
            ("vm", ["虚拟机", "异常停止", "未运行", "virtualization", "vz", "磁盘", "disk"]),
        ]
        for (code, keys) in table where keys.contains(where: { m.contains($0) }) { return code }
        return "other"
    }

    /// The guest's Claude plan, only as a known tier.
    public static func plan(_ raw: String?) -> String? {
        guard let p = raw?.lowercased() else { return nil }
        for tier in ["enterprise", "team", "max", "pro", "free"] where p.contains(tier) { return tier }
        return "other"
    }

    private static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }

    /// Only `name`, `version`, `built_at`, `capabilities` and boolean `release_policy` flags, each
    /// checked against a strict shape (anything else, or an odd value, is dropped).
    public static func manifest(_ data: Data?) -> [String: Any] {
        guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ["present": false] }
        var out: [String: Any] = ["present": true]
        if let v = obj["name"] as? String, matches(v, "^[A-Za-z0-9._-]{1,64}$") { out["name"] = v }
        if let v = obj["version"] as? String, matches(v, "^[A-Za-z0-9.+-]{1,40}$") { out["version"] = v }
        if let v = obj["built_at"] as? String, let d = ISO8601DateFormatter().date(from: v) {
            out["built_at"] = ISO8601DateFormatter().string(from: d)
        }
        if let caps = obj["capabilities"] as? [String] {
            out["capabilities"] = Array(caps.filter { matches($0, "^[a-z0-9_]{1,40}$") }.prefix(32)).sorted()
        }
        if let rp = obj["release_policy"] as? [String: Any] {
            var flags: [String: Bool] = [:]
            for (k, v) in rp where matches(k, "^[a-z0-9_]{1,40}$") {
                if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { flags[k] = n.boolValue }
            }
            out["release_policy"] = flags
        }
        return out
    }

    /// Default routes as interface + gateway class only (no address), plus the tunnel interface count.
    public static func routes(_ table: String) -> String {
        var lines = ["# netstat -rn -f inet：仅默认路由的接口与网关类别（不含任何地址）"]
        var tunnels = Set<String>()
        for raw in table.split(separator: "\n") {
            let cols = raw.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if let iface = cols.last, iface.hasPrefix("utun") { tunnels.insert(iface) }
            guard cols.first == "default", cols.count >= 2 else { continue }
            let iface = cols.last.flatMap { matches($0, "^[a-z]{1,10}[0-9]{0,4}$") ? $0 : nil } ?? "?"
            let gw = cols[1]
            let kind = gw.hasPrefix("link#") ? "link" : (gw.split(separator: ".").count == 4 && Int(gw.split(separator: ".")[0]) != nil
                ? (Redactor.keepsIPv4(gw) ? "private" : "public") : "other")
            lines.append("default dev \(iface) (gateway: \(kind))")
        }
        lines.append("utun 接口数：\(tunnels.count)")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Allocated (on-disk) size of a file tree: sparse disks count only blocks actually used. An APFS clone
/// reports its blocks as its own even while they are shared with the base, so per-account figures are
/// clone accounting and their sum overstates the real footprint (the UI says so).
public enum DiskUsage {
    public static func allocatedBytes(_ url: URL) -> Int64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return 0 }
        if (st.st_mode & S_IFMT) != S_IFDIR { return Int64(st.st_blocks) * 512 }
        var total = Int64(st.st_blocks) * 512
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: []) else { return total }
        for case let f as URL in e {
            var s = stat()
            if lstat(f.path, &s) == 0 { total += Int64(s.st_blocks) * 512 }
        }
        return total
    }

    public static func format(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useMB, .useGB]
        return f.string(fromByteCount: bytes)
    }
}

extension XrayDiagnostics {
    /// For export: only lines exactly as `XrayDiagnosticLog` writes them (`<ISO8601> xray: <label>[ (status N)]`)
    /// survive; anything else (a tampered or foreign file) is dropped and counted.
    public static func sanitizedLog(_ text: String) -> String {
        let labels = allLabels
        var kept: [String] = [], dropped = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[1] == "xray:", ISO8601DateFormatter().date(from: String(parts[0])) != nil else { dropped += 1; continue }
            var rest = String(parts[2])
            if let r = rest.range(of: #" \(status -?\d+\)$"#, options: .regularExpression) { rest.removeSubrange(r) }
            guard labels.contains(rest) else { dropped += 1; continue }
            kept.append(String(line))
        }
        if dropped > 0 { kept.append("（已丢弃 \(dropped) 行非标准内容）") }
        return kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"
    }
}

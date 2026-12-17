import Foundation

/// A parsed proxy node link. Holds secrets: never log or persist outside the SecretStore.
public struct NodeSpec: Equatable, Sendable {
    public enum Proto: String, Sendable, CaseIterable {
        case socks5, http, vless, vmess, trojan, shadowsocks, hysteria2
        public var label: String {
            switch self {
            case .socks5: return "SOCKS5"
            case .http: return "HTTP"
            case .vless: return "VLESS"
            case .vmess: return "VMess"
            case .trojan: return "Trojan"
            case .shadowsocks: return "Shadowsocks"
            case .hysteria2: return "Hysteria2"
            }
        }
    }

    public var proto: Proto
    public var host: String

    /// Protocols the wizard accepts in this release. Hysteria2 has never been verified against a live
    /// server end to end, so it is refused until a later version (m1-retake-plan.md §2.2 item 4).
    public static let disabledProtocols: [Proto: String] = [
        .hysteria2: "当前不支持 Hysteria2，请换用支持的网络链接。",
    ]

    /// Why this node can't be used in this release, if it can't.
    public var unsupportedReason: String? { Self.disabledProtocols[proto] }
    public var port: Int
    /// SOCKS/HTTP user, VLESS/VMess UUID, Trojan/Hysteria2 password, SS method.
    public var user: String?
    /// SOCKS/HTTP password, SS password.
    public var password: String?
    /// Query parameters (security, sni, pbk, sid, fp, type, flow, path, host, ...).
    public var params: [String: String]
    public var fragment: String?

    public init(proto: Proto, host: String, port: Int, user: String? = nil, password: String? = nil,
                params: [String: String] = [:], fragment: String? = nil) {
        self.proto = proto; self.host = host; self.port = port; self.user = user
        self.password = password; self.params = params; self.fragment = fragment
    }

    /// Numeric IPv4 literal host (the gateway only accepts these).
    public var ipv4Host: String? { IPv4.isLiteral(host) ? host : nil }

    /// Non-secret label for config.json / UI: `SOCKS5 · 198.51.100.77:6159`.
    public var preview: String { "\(proto.label) · \(host):\(port)" }

    /// Plain SOCKS5 with a numeric IPv4 server. Informational only: since M2a every node,
    /// including single-hop SOCKS5, runs through the Xray child (uniform physical-NIC binding).
    public var isDirectSOCKS5: Bool { proto == .socks5 && ipv4Host != nil }

    /// Pinned first-hop IPv4 (`?dial_ip=`), resolved once at setup so runtime needs no host DNS.
    public var dialIP: String? { params["dial_ip"].flatMap { IPv4.isLiteral($0) ? $0 : nil } }
}

public enum NodeParseError: Error, Equatable, CustomStringConvertible {
    case empty, unsupportedScheme(String), missingHost, badPort, malformed(String), subscriptionOrWebpage, multipleLinks
    public var description: String {
        switch self {
        case .empty: return "请粘贴网络链接"
        case .unsupportedScheme(let s): return "不支持的协议：\(s)"
        case .missingHost: return "缺少服务器地址"
        case .badPort: return "端口无效"
        case .malformed(let m): return "链接格式错误：\(m)"
        case .subscriptionOrWebpage:
            return "这是订阅或网页地址，不能直接使用。请在软件里复制单条网络链接（vless://、vmess://、trojan://、ss://、socks5://）。"
        case .multipleLinks:
            return "一次只能粘贴一条网络链接"
        }
    }
}

public enum NodeURI {
    public static func parse(_ raw: String) -> Result<NodeSpec, NodeParseError> {
        parse(raw, strictHTTP: true)
    }

    /// Parses an already-stored proxy credential (for example from an older `.cchbackup` archive) without
    /// rejecting legacy portless/unauthenticated `http://` links that `cch-nethelper` accepts.
    public static func parseStored(_ raw: String) -> Result<NodeSpec, NodeParseError> {
        parse(raw, strictHTTP: false)
    }

    private static func parse(_ raw: String, strictHTTP: Bool) -> Result<NodeSpec, NodeParseError> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        if Self.containsMultipleLinesOrLinks(text) { return .failure(.multipleLinks) }
        guard let schemeEnd = text.range(of: "://") else {
            return .failure(.malformed("缺少协议头（如 socks5://、vless://）"))
        }
        let rawScheme = text[..<schemeEnd.lowerBound]
        guard Self.isValidScheme(rawScheme) else { return .failure(.malformed("无法识别的链接")) }
        let scheme = rawScheme.lowercased()
        switch scheme {
        case "socks5", "socks", "socks5h": return generic(text, .socks5, defaultPort: 1080)
        case "http", "https":
            let defaultPort = scheme == "https" ? 443 : 80
            return strictHTTP ? httpProxy(text, defaultPort: defaultPort) : generic(text, .http, defaultPort: defaultPort)
        case "vless": return generic(text, .vless, defaultPort: 443)
        case "trojan": return generic(text, .trojan, defaultPort: 443)
        case "hysteria2", "hy2": return generic(text, .hysteria2, defaultPort: 443)
        case "vmess": return vmess(String(text[schemeEnd.upperBound...]))
        case "ss": return shadowsocks(text)
        default: return .failure(.unsupportedScheme(String(scheme)))
        }
    }

    static func containsMultipleLinesOrLinks(_ text: String) -> Bool {
        if text.contains(where: { $0 == "\n" || $0 == "\r" }) { return true }
        return text.split(whereSeparator: \.isWhitespace).filter { $0.contains("://") }.count > 1
    }

    /// RFC 3986 scheme syntax (`ALPHA *( ALPHA / DIGIT / "+" / "-" / "." )`), bounded so arbitrary input
    /// before a later `://` can never be echoed back as a scheme name.
    static func isValidScheme(_ s: Substring) -> Bool {
        guard let first = s.first, s.count <= 24, first.isASCII, first.isLetter else { return false }
        return s.dropFirst().allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == ".")
        }
    }

    /// The design's one-line preview under the link field.
    public static func preview(_ raw: String) -> String {
        switch parse(raw) {
        case .success(let n): return n.preview
        case .failure: return "请粘贴有效的网络链接"
        }
    }

    private static let allowedHTTPProxyQueryKeys: Set<String> = [
        "dial_ip", "sni", "serverName", "fp", "alpn", "security",
    ]

    /// HTTP/HTTPS proxy links must look like a proxy endpoint (root/empty path, only nethelper TLS/dial query
    /// parameters, and an explicit port or username), rejecting airport subscription URLs and webpages (#207).
    private static func httpProxy(_ text: String, defaultPort: Int) -> Result<NodeSpec, NodeParseError> {
        guard let range = text.range(of: "://") else { return .failure(.malformed("缺少协议头")) }
        guard let comps = URLComponents(string: "x://" + text[range.upperBound...]) else {
            return .failure(.malformed("无法解析"))
        }
        guard let host = comps.host, !host.isEmpty else { return .failure(.missingHost) }
        let pathAllowed = comps.path.isEmpty || comps.path == "/"
        let queryItems = comps.queryItems ?? []
        let queryAllowed = (comps.percentEncodedQuery == nil || !queryItems.isEmpty)
            && queryItems.allSatisfy { allowedHTTPProxyQueryKeys.contains($0.name) }
        let hasProxyAuthority = comps.port != nil || !(comps.percentEncodedUser ?? "").isEmpty
        guard pathAllowed, queryAllowed, hasProxyAuthority else {
            return .failure(.subscriptionOrWebpage)
        }
        return generic(text, .http, defaultPort: defaultPort)
    }

    private static func generic(_ text: String, _ proto: NodeSpec.Proto, defaultPort: Int) -> Result<NodeSpec, NodeParseError> {
        // URLComponents rejects some schemes' userinfo; normalize scheme to a placeholder.
        guard let range = text.range(of: "://") else { return .failure(.malformed("缺少协议头")) }
        guard let comps = URLComponents(string: "x://" + text[range.upperBound...]) else { return .failure(.malformed("无法解析")) }
        guard let host = comps.host, !host.isEmpty else { return .failure(.missingHost) }
        let port = comps.port ?? defaultPort
        guard (1...65535).contains(port) else { return .failure(.badPort) }
        var params: [String: String] = [:]
        for item in comps.queryItems ?? [] { params[item.name] = item.value ?? "" }
        let user = comps.percentEncodedUser.flatMap { $0.removingPercentEncoding ?? $0 }
        let pass = comps.percentEncodedPassword.flatMap { $0.removingPercentEncoding ?? $0 }
        if [.vless, .trojan, .hysteria2].contains(proto), (user ?? "").isEmpty {
            return .failure(.malformed("缺少 UUID/密码"))
        }
        let host6 = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
        return .success(NodeSpec(proto: proto, host: host6, port: port, user: user, password: pass,
                                 params: params, fragment: comps.fragment))
    }

    /// Returns `raw` with `dial_ip=<ip>` set (replacing any existing value), inserted before the
    /// `#fragment`. Works for every scheme, including `vmess://<b64>?dial_ip=` and legacy `ss://<b64>?`.
    public static func withDialIP(_ raw: String, ip: String?) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var fragment = ""
        if let hash = text.firstIndex(of: "#") { fragment = String(text[hash...]); text = String(text[..<hash]) }
        var query: [Substring] = []
        if let q = text.firstIndex(of: "?") {
            query = text[text.index(after: q)...].split(separator: "&").filter { !$0.hasPrefix("dial_ip=") && $0 != "dial_ip" }
            text = String(text[..<q])
        }
        if let ip { query.append(Substring("dial_ip=" + ip)) }
        return text + (query.isEmpty ? "" : "?" + query.joined(separator: "&")) + fragment
    }

    /// The node the Mac dials first: the front in two-hop mode, else the exit.
    public static func firstHop(_ secret: ProxySecret) -> String {
        secret.isTwoHop ? (secret.front ?? secret.exit) : secret.exit
    }

    /// `k=v&...` → dictionary (percent-decoded).
    static func queryParams(_ q: Substring) -> [String: String] {
        var out: [String: String] = [:]
        for pair in q.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let k = String(kv[0]).removingPercentEncoding ?? String(kv[0])
            out[k] = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
        }
        return out
    }

    private static func vmess(_ body: String) -> Result<NodeSpec, NodeParseError> {
        var b64 = body.split(separator: "#", maxSplits: 1).first.map(String.init) ?? body
        // Extra query after the base64 payload (e.g. `?dial_ip=`): not part of the JSON.
        var extra: [String: String] = [:]
        if let q = b64.firstIndex(of: "?") {
            extra = queryParams(b64[b64.index(after: q)...])
            b64 = String(b64[..<q])
        }
        guard let data = Base64.decodeLenient(b64),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(.malformed("VMess base64/JSON"))
        }
        func s(_ k: String) -> String? {
            if let v = obj[k] as? String { return v }
            if let v = obj[k] as? Int { return String(v) }
            return nil
        }
        guard let host = s("add"), !host.isEmpty else { return .failure(.missingHost) }
        guard let port = s("port").flatMap(Int.init), (1...65535).contains(port) else { return .failure(.badPort) }
        guard let id = s("id"), !id.isEmpty else { return .failure(.malformed("缺少 UUID")) }
        var params: [String: String] = [:]
        for k in ["aid", "net", "type", "host", "path", "tls", "sni", "alpn", "fp", "scy"] {
            if let v = s(k), !v.isEmpty { params[k] = v }
        }
        if let d = extra["dial_ip"] { params["dial_ip"] = d }
        return .success(NodeSpec(proto: .vmess, host: host, port: port, user: id, params: params, fragment: s("ps")))
    }

    /// `ss://base64(method:pass)@host:port` (SIP002) or `ss://base64(method:pass@host:port)`.
    private static func shadowsocks(_ text: String) -> Result<NodeSpec, NodeParseError> {
        var rest = String(text.dropFirst("ss://".count))
        var fragment: String?
        if let hash = rest.firstIndex(of: "#") {
            fragment = String(rest[rest.index(after: hash)...]).removingPercentEncoding
            rest = String(rest[..<hash])
        }
        if let at = rest.lastIndex(of: "@") {
            let userinfo = String(rest[..<at])
            let decoded = Base64.decodeLenient(userinfo).flatMap { String(data: $0, encoding: .utf8) }
                ?? userinfo.removingPercentEncoding ?? userinfo
            guard let colon = decoded.firstIndex(of: ":") else { return .failure(.malformed("SS 方法/密码")) }
            let method = String(decoded[..<colon]), pass = String(decoded[decoded.index(after: colon)...])
            guard case .success(var spec) = generic("ss://x@" + rest[rest.index(after: at)...], .shadowsocks, defaultPort: 8388) else {
                return .failure(.missingHost)
            }
            spec.user = method; spec.password = pass; spec.fragment = fragment
            return .success(spec)
        }
        // Legacy form: the whole `method:pass@host:port` is base64, optionally followed by `?query`.
        var query = ""
        if let q = rest.firstIndex(of: "?") { query = String(rest[q...]); rest = String(rest[..<q]) }
        guard let data = Base64.decodeLenient(rest), let whole = String(data: data, encoding: .utf8),
              let at = whole.lastIndex(of: "@") else {
            return .failure(.malformed("SS base64"))
        }
        let userinfo = Data(whole[..<at].utf8).base64EncodedString()
        return shadowsocks("ss://\(userinfo)@\(whole[whole.index(after: at)...])" + query
                           + (fragment.map { "#" + $0 } ?? ""))
    }
}

public enum Base64 {
    /// Accepts URL-safe alphabet and missing padding.
    public static func decodeLenient(_ s: String) -> Data? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }
}

public enum IPv4 {
    public static func isLiteral(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { p in
            !p.isEmpty && p.count <= 3 && p.allSatisfy(\.isASCII) && p.allSatisfy(\.isNumber)
                && (Int(p).map { $0 <= 255 } ?? false) && !(p.count > 1 && p.first == "0")
        }
    }
}

/// Classifies raw user input in proxy fields: valid link, bare residential-proxy shorthand that can be
/// rewritten into `socks5://` or `http://`, or a plain-language error without echoing credentials (#207).
public enum NodeInput {
    public enum Tone: Equatable, Sendable {
        case neutral, valid, warning, error
    }

    public struct Conversion: Equatable, Sendable {
        public let hint: String
        public let socks5: String
        public let http: String

        public init(hint: String, socks5: String, http: String) {
            self.hint = hint
            self.socks5 = socks5
            self.http = http
        }
    }

    public enum Classification: Equatable, Sendable {
        case empty
        case valid(NodeSpec)
        case unsupported(String)
        case convert(Conversion)
        case invalid(String)

        public var tone: Tone {
            switch self {
            case .empty: return .neutral
            case .valid: return .valid
            case .unsupported, .convert: return .warning
            case .invalid: return .error
            }
        }

        public var blockingMessage: String? {
            switch self {
            case .empty: return NodeParseError.empty.description
            case .valid: return nil
            case .unsupported(let reason): return reason
            case .convert(let conversion): return conversion.hint
            case .invalid(let reason): return reason
            }
        }
    }

    private static let subscriptionImportSchemes: Set<String> = [
        "clash", "clash-verge", "clashx", "stash", "shadowrocket", "sing-box",
        "hiddify", "sub", "quantumult-x", "surge", "loon", "v2rayng",
    ]

    private static let unsupportedProxyLabels: [String: String] = [
        "ssr": "ShadowsocksR（ssr://）",
        "tuic": "TUIC",
        "hysteria": "Hysteria v1",
        "wireguard": "WireGuard",
        "wg": "WireGuard",
        "anytls": "AnyTLS",
        "naive": "NaiveProxy",
        "naive+https": "NaiveProxy",
        "naive+quic": "NaiveProxy",
    ]

    private static let unreservedUserInfo: CharacterSet = {
        var cs = CharacterSet()
        cs.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return cs
    }()

    public static func classify(_ raw: String) -> Classification {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .empty }
        if NodeURI.containsMultipleLinesOrLinks(text) {
            return .invalid(NodeParseError.multipleLinks.description)
        }
        if let schemeEnd = text.range(of: "://") {
            let rawScheme = text[..<schemeEnd.lowerBound]
            guard NodeURI.isValidScheme(rawScheme) else {
                return .invalid(NodeParseError.malformed("无法识别的链接").description)
            }
            let scheme = rawScheme.lowercased()
            if subscriptionImportSchemes.contains(scheme) {
                return .invalid("这是订阅导入链接，请复制单条网络链接。")
            }
            if let label = unsupportedProxyLabels[scheme] {
                return .invalid("暂不支持 \(label)，请换用 vless://、trojan://、ss:// 或 socks5://。")
            }
            switch NodeURI.parse(text) {
            case .success(let spec):
                if let reason = spec.unsupportedReason { return .unsupported(reason) }
                return .valid(spec)
            case .failure(let err):
                return .invalid(err.description)
            }
        }

        if let conversion = detectBareProxy(text) {
            return .convert(conversion)
        }
        if isBase64SubscriptionPayload(text) {
            return .invalid("这是订阅内容，请只复制其中一条网络链接。")
        }
        switch NodeURI.parse(text) {
        case .success(let spec):
            if let reason = spec.unsupportedReason { return .unsupported(reason) }
            return .valid(spec)
        case .failure(let err):
            return .invalid(err.description)
        }
    }

    private static func detectBareProxy(_ text: String) -> Conversion? {
        guard !text.contains(where: \.isWhitespace),
              !text.contains("["), !text.contains("]") else { return nil }

        let parts = text.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
        if parts.count == 4 {
            let host = String(parts[0])
            let user = String(parts[2])
            let pass = String(parts[3])
            if isConvertibleHost(host), let port = parsePort(parts[1]),
               !user.isEmpty, !pass.isEmpty {
                let auth = "\(encodeUserInfo(user)):\(encodeUserInfo(pass))@"
                let hostLabel = IPv4.isLiteral(host) ? "IP" : "地址"
                return Conversion(
                    hint: "识别到 \(hostLabel):端口:用户名:密码 格式",
                    socks5: "socks5://\(auth)\(host):\(port)",
                    http: "http://\(auth)\(host):\(port)"
                )
            }
        }

        if let at = text.lastIndex(of: "@") {
            let userinfo = text[..<at]
            let endpoint = text[text.index(after: at)...]
            if let uColon = userinfo.firstIndex(of: ":") {
                let user = String(userinfo[..<uColon])
                let pass = String(userinfo[userinfo.index(after: uColon)...])
                let epParts = endpoint.split(separator: ":", omittingEmptySubsequences: false)
                if !user.isEmpty, !pass.isEmpty, epParts.count == 2 {
                    let host = String(epParts[0])
                    if isConvertibleHost(host), let port = parsePort(epParts[1]) {
                        let auth = "\(encodeUserInfo(user)):\(encodeUserInfo(pass))@"
                        let hostLabel = IPv4.isLiteral(host) ? "IP" : "地址"
                        return Conversion(
                            hint: "识别到 用户名:密码@\(hostLabel):端口 格式",
                            socks5: "socks5://\(auth)\(host):\(port)",
                            http: "http://\(auth)\(host):\(port)"
                        )
                    }
                }
            }
        }

        if parts.count == 2 {
            let host = String(parts[0])
            guard isConvertibleHost(host), let port = parsePort(parts[1]) else { return nil }
            let hostLabel = IPv4.isLiteral(host) ? "IP" : "地址"
            return Conversion(
                hint: "识别到 \(hostLabel):端口 格式",
                socks5: "socks5://\(host):\(port)",
                http: "http://\(host):\(port)"
            )
        }
        return nil
    }

    private static func parsePort(_ s: Substring) -> Int? {
        guard !s.isEmpty, s.count <= 5, s.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = Int(s), (1...65535).contains(port) else { return nil }
        return port
    }

    private static func isConvertibleHost(_ host: String) -> Bool {
        IPv4.isLiteral(host) || isDottedDomain(host)
    }

    private static func isDottedDomain(_ s: String) -> Bool {
        guard s.count <= 253 else { return false }
        let labels = s.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let tld = labels.last, tld.count >= 2,
              tld.allSatisfy({ $0.isASCII && $0.isLetter }) else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63
                && label.first != "-" && label.last != "-"
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    private static func encodeUserInfo(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: unreservedUserInfo) ?? s
    }

    private static func isBase64SubscriptionPayload(_ text: String) -> Bool {
        guard text.count >= 16, !text.contains(where: \.isWhitespace),
              let data = Base64.decodeLenient(text),
              let decoded = String(data: data, encoding: .utf8) else { return false }
        return decoded.contains("://")
    }
}

/// What the SecretStore keeps per account (`secrets/<id>.json`).
public struct ProxySecret: Codable, Equatable, Sendable {
    /// Full exit-node link (fixed IP node).
    public var exit: String
    /// Optional encrypted front for two-hop mode.
    public var front: String?

    public init(exit: String, front: String? = nil) { self.exit = exit; self.front = front }

    public var isTwoHop: Bool { !(front ?? "").isEmpty }

    /// True only for a single-hop SOCKS5 node (including `socks://`, `socks5://`, `socks5h://` aliases).
    public var isSingleHopSOCKS5: Bool {
        guard !isTwoHop, case .success(let spec) = NodeURI.parseStored(exit) else { return false }
        return spec.proto == .socks5
    }
}

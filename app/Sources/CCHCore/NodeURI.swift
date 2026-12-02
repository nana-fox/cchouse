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
        .hysteria2: "Hysteria2 尚未经过真机验证，本版本暂不支持（留待后续版本），请换用 VLESS / Trojan / SS / SOCKS5 节点。",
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
    case empty, unsupportedScheme(String), missingHost, badPort, malformed(String)
    public var description: String {
        switch self {
        case .empty: return "请粘贴节点链接"
        case .unsupportedScheme(let s): return "不支持的协议：\(s)"
        case .missingHost: return "缺少服务器地址"
        case .badPort: return "端口无效"
        case .malformed(let m): return "链接格式错误：\(m)"
        }
    }
}

public enum NodeURI {
    public static func parse(_ raw: String) -> Result<NodeSpec, NodeParseError> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        guard let schemeEnd = text.range(of: "://") else { return .failure(.malformed("缺少 ://")) }
        let scheme = text[..<schemeEnd.lowerBound].lowercased()
        switch scheme {
        case "socks5", "socks", "socks5h": return generic(text, .socks5, defaultPort: 1080)
        case "http", "https": return generic(text, .http, defaultPort: scheme == "https" ? 443 : 80)
        case "vless": return generic(text, .vless, defaultPort: 443)
        case "trojan": return generic(text, .trojan, defaultPort: 443)
        case "hysteria2", "hy2": return generic(text, .hysteria2, defaultPort: 443)
        case "vmess": return vmess(String(text[schemeEnd.upperBound...]))
        case "ss": return shadowsocks(text)
        default: return .failure(.unsupportedScheme(String(scheme)))
        }
    }

    /// The design's one-line preview under the link field.
    public static func preview(_ raw: String) -> String {
        switch parse(raw) {
        case .success(let n): return n.preview
        case .failure: return "请粘贴有效的节点链接"
        }
    }

    private static func generic(_ text: String, _ proto: NodeSpec.Proto, defaultPort: Int) -> Result<NodeSpec, NodeParseError> {
        // URLComponents rejects some schemes' userinfo; normalize scheme to a placeholder.
        guard let range = text.range(of: "://") else { return .failure(.malformed("缺少 ://")) }
        guard let comps = URLComponents(string: "x://" + text[range.upperBound...]) else { return .failure(.malformed("无法解析")) }
        guard let host = comps.host, !host.isEmpty else { return .failure(.missingHost) }
        let port = comps.port ?? defaultPort
        guard (1...65535).contains(port) else { return .failure(.badPort) }
        var params: [String: String] = [:]
        for item in comps.queryItems ?? [] { params[item.name] = item.value ?? "" }
        let user = comps.user.flatMap { $0.removingPercentEncoding ?? $0 }
        let pass = comps.password.flatMap { $0.removingPercentEncoding ?? $0 }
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

/// What the SecretStore keeps per account (`secrets/<id>.json`).
public struct ProxySecret: Codable, Equatable, Sendable {
    /// Full exit-node link (fixed IP node).
    public var exit: String
    /// Optional encrypted front for two-hop mode.
    public var front: String?

    public init(exit: String, front: String? = nil) { self.exit = exit; self.front = front }

    public var isTwoHop: Bool { !(front ?? "").isEmpty }
}

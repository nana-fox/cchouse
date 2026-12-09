import Foundation

/// A classified `cch-nethelper` failure (stderr of a non-zero exit).
///
/// nethelper prints only fixed messages (never request fields). Two shapes are accepted:
/// - `code: 中文说明` — the current text form (`dns_probe_failed: …`, `dns_hijack_fake_ip: …`);
/// - `{"error_code":"…","message":"…"}` (or `"code"`) — the structured JSON line.
/// Unknown codes keep their text and fall back to `.unknown`, so a newer helper never breaks the UI.
public struct NetHelperFailure: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Kind: String, Sendable, CaseIterable {
        /// The node / front could not be reached (TCP connect, timeout, reset, CONNECT refused).
        case upstreamConnect
        /// TLS / REALITY handshake with the node failed (wrong pbk/sni/shortId, MITM, real certificate).
        case tlsHandshake
        /// The node rejected our credentials.
        case proxyAuth
        /// Guest TCP DNS checks through the node failed on ports 53 and 443.
        case dnsProbe
        /// DNS answers in reserved space (local fake-ip / DNS hijack).
        case dnsHijack
        /// The HTTPS exit-IP lookup failed after the tunnel and DNS checks passed.
        case exitLookup
        /// The request / node link was rejected before any network I/O.
        case config
        case unknown
    }

    /// Machine code as printed by the helper (`dns_probe_failed`), if any.
    public var code: String?
    /// Fixed human text from the helper (without the code prefix).
    public var message: String
    public var kind: Kind

    /// Code → kind. Includes the codes planned in m1-retake-plan.md §2.1 item 2 (separate upstream /
    /// TLS-REALITY / auth / DNS / fake-ip errors) so they light up the right wizard step as soon as
    /// the helper emits them.
    static let codes: [String: Kind] = [
        "upstream_connect_failed": .upstreamConnect, "upstream_unreachable": .upstreamConnect,
        "upstream_timeout": .upstreamConnect, "proxy_connect_failed": .upstreamConnect,
        "connect_failed": .upstreamConnect, "front_connect_failed": .upstreamConnect,
        "tls_handshake_failed": .tlsHandshake, "reality_handshake_failed": .tlsHandshake,
        "tls_failed": .tlsHandshake, "reality_failed": .tlsHandshake, "reality_real_certificate": .tlsHandshake,
        "proxy_auth_failed": .proxyAuth, "socks_auth_failed": .proxyAuth, "auth_failed": .proxyAuth,
        "dns_probe_failed": .dnsProbe,
        "dns_hijack_fake_ip": .dnsHijack,
        "exit_lookup_failed": .exitLookup, "ip_lookup_failed": .exitLookup, "lookup_failed": .exitLookup,
        "exit_probe_failed": .exitLookup, "probe_failed": .exitLookup,
        "invalid_request": .config, "invalid_config": .config, "config_invalid": .config,
        "entropy_failed": .unknown, "helper_io_failed": .unknown,
    ]

    public init(code: String?, message: String, kind: Kind) {
        self.code = code; self.message = message; self.kind = kind
    }

    /// Parses helper stderr (first non-empty line; capped). `status` is only used when stderr is empty.
    public init(stderr: Data, status: Int32 = 1) {
        let text = String(decoding: stderr.prefix(2048), as: UTF8.self)
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        guard !line.isEmpty else {
            self.init(code: nil, message: "cch-nethelper 退出码 \(status)", kind: .unknown)
            return
        }
        if line.hasPrefix("{"), let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
           let code = ((obj["error_code"] ?? obj["code"]) as? String).map(Self.normalize), !code.isEmpty {
            let msg = (obj["message"] as? String) ?? (obj["detail"] as? String) ?? ""
            self.init(code: code, message: String(msg.prefix(400)), kind: Self.kind(code: code, message: msg))
            return
        }
        if let colon = line.range(of: ":"), Self.isCode(line[..<colon.lowerBound]) {
            let code = Self.normalize(String(line[..<colon.lowerBound]))
            let msg = line[colon.upperBound...].trimmingCharacters(in: .whitespaces)
            self.init(code: code, message: String(msg.prefix(400)), kind: Self.kind(code: code, message: msg))
            return
        }
        self.init(code: nil, message: String(line.prefix(400)), kind: Self.kind(code: nil, message: line))
    }

    static func normalize(_ code: String) -> String { code.trimmingCharacters(in: .whitespaces).lowercased() }

    /// `snake_case` identifiers with at least one underscore (so `REALITY: …` prose isn't a code).
    static func isCode<S: StringProtocol>(_ s: S) -> Bool {
        !s.isEmpty && s.count <= 64 && s.contains("_")
            && s.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "_" }
    }

    static func kind(code: String?, message: String) -> Kind {
        if let code, let k = codes[code] { return k }
        // Codes we don't know yet: infer from the code itself, then from the fixed message text.
        let hay = ((code ?? "") + " " + message).lowercased()
        if hay.contains("fake_ip") || hay.contains("fake-ip") || hay.contains("hijack") { return .dnsHijack }
        if hay.contains("dns") { return .dnsProbe }
        if hay.contains("auth") { return .proxyAuth }
        if hay.contains("reality") || hay.contains("tls") || hay.contains("handshake") || hay.contains("certificate") { return .tlsHandshake }
        if hay.contains("upstream") || hay.contains("unreachable") || hay.contains("connect") || hay.contains("timeout") { return .upstreamConnect }
        if hay.contains("exit probe") || hay.contains("lookup") { return .exitLookup }
        if hay.contains("invalid") || hay.contains("usage") || hay.contains("too large") { return .config }
        return .unknown
    }

    /// Short Chinese title for the failing check.
    public var title: String {
        switch kind {
        case .upstreamConnect: return "连接节点失败"
        case .tlsHandshake: return "TLS/REALITY 握手失败"
        case .proxyAuth: return "节点认证失败"
        case .dnsProbe: return "经节点的 DNS 检查失败"
        case .dnsHijack: return "DNS 被劫持（fake-ip）"
        case .exitLookup: return "出口 IP 查询失败"
        case .config: return "节点参数被拒绝"
        case .unknown: return "检测失败"
        }
    }

    /// User-facing hint for kinds whose helper text may still be generic.
    public var hint: String? {
        switch kind {
        case .upstreamConnect: return "请确认节点地址、端口可达，两跳时前置节点也要可用。"
        case .tlsHandshake: return "请核对 VLESS REALITY 的 pbk / sni / sid / flow 是否与服务端一致，或节点是否被重定向。"
        case .proxyAuth: return "请核对节点的用户名、密码或 UUID。"
        case .dnsProbe: return "经节点的客机 TCP DNS（TCP 53 / 443）检查失败，请确认节点允许访问解析器并能返回有效 DNS 应答。"
        case .dnsHijack: return "若节点是本机 Clash/Surge 等代理端口，请关闭其 fake-ip / DNS 劫持，或改用远端节点。"
        case .exitLookup, .config, .unknown: return nil
        }
    }

    /// The user must change something (node / local proxy settings); retrying the same node won't help.
    public var needsUserAction: Bool { [.dnsHijack, .proxyAuth, .config].contains(kind) }

    public var description: String {
        let body = message.isEmpty ? (code ?? "") : (code.map { "\($0): \(message)" } ?? message)
        var s = "\(title)：\(body)"
        if let hint, !message.contains(hint) { s += "\n" + hint }
        return s
    }
}

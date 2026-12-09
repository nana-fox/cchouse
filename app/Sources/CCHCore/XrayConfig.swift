import Foundation

/// Swift-side guard rails for the Xray config. The config itself is produced only by
/// `cch-nethelper xray-config` (the single authority for node links → Xray JSON, m1-retake-plan.md
/// §2.2 item 4); there is no Swift fallback builder. This file keeps:
/// - the one-time loopback inbound credentials handed to nethelper;
/// - `validate`: independent re-check of the hard invariants on whatever nethelper returned;
/// - `withDiagnosticsLogging`: Xray logs at `info` to its stdout/stderr, which the supervisor reduces
///   to fixed categories (`XrayDiagnostics`) — never to disk as raw text.
public enum XrayConfig {
    public struct Inbound: Equatable, Sendable {
        public var port: UInt16
        public var user: String
        public var pass: String
        public init(port: UInt16, user: String, pass: String) { self.port = port; self.user = user; self.pass = pass }

        /// Random one-time credentials kept in memory only.
        public static func random(port: UInt16) -> Inbound {
            Inbound(port: port, user: "u" + randomToken(12), pass: randomToken(32))
        }
    }

    public enum BuildError: Error, Equatable, CustomStringConvertible {
        case unsupported(String), invalid(String)
        public var description: String {
            switch self {
            case .unsupported(let s): return "暂不支持：\(s)"
            case .invalid(let s): return "代理参数无效：\(s)"
            }
        }
    }

    /// Hard invariants: no freedom/direct/dns outbound, every inbound on loopback, blackhole default.
    public static func validate(_ config: [String: Any]) throws {
        let banned: Set<String> = ["freedom", "direct", "dns", "loopback"]
        for o in config["outbounds"] as? [[String: Any]] ?? [] {
            let proto = (o["protocol"] as? String ?? "").lowercased()
            if banned.contains(proto) { throw BuildError.invalid("禁止 \(proto) 出站") }
        }
        guard let inbounds = config["inbounds"] as? [[String: Any]], !inbounds.isEmpty else {
            throw BuildError.invalid("缺少入站")
        }
        for i in inbounds where (i["listen"] as? String) != "127.0.0.1" {
            throw BuildError.invalid("入站必须只监听 127.0.0.1")
        }
        if let first = (config["outbounds"] as? [[String: Any]])?.first, first["protocol"] as? String != "blackhole" {
            throw BuildError.invalid("默认出站必须是 blackhole")
        }
    }

    /// Xray log level for the supervised child. Its output goes to a pipe that only ever yields
    /// `XrayDiagnostics` category labels; access logging stays off (it would carry destinations).
    /// `info`, not `warning`: Xray 26.x reports an outbound TLS/REALITY failure ("failed to process
    /// outbound traffic > … x509: certificate …") only at Info, so `warning` hid the very evidence the
    /// wizard needs to say 「TLS 握手失败」 instead of a generic connect error (M1 gate N4).
    public static let childLogLevel = "info"

    /// Same config with `log` replaced: `info` to stdout/stderr, no access log, no DNS log.
    /// (nethelper's default is `none`, which hides every handshake / dial failure.)
    public static func withDiagnosticsLogging(_ config: [String: Any]) -> [String: Any] {
        var c = config
        c["log"] = ["loglevel": childLogLevel, "access": "none", "dnsLog": false] as [String: Any]
        return c
    }
}

public func randomToken(_ length: Int) -> String {
    let alphabet = Array("abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    var rng = SystemRandomNumberGenerator()
    return String((0..<length).map { _ in alphabet[Int(rng.next(upperBound: UInt32(alphabet.count)))] })
}

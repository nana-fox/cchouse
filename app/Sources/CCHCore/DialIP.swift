import Foundation

/// `cch-nethelper resolve-dial-ip`: stdin `{"host":"…","timeout_ms":5000}`, stdout
/// `{"host":"…","ip":"…","source":"…"}`. Resolves a first-hop domain once (DoH over the physical NIC,
/// fake-ip / reserved answers refused) so the stored link can pin `dial_ip` and runtime needs no host DNS.
public enum DialIP {
    public struct Resolved: Equatable, Sendable {
        public var ip: String
        public var source: String
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case helperMissing, badOutput, mismatch
        public var description: String {
            switch self {
            case .helperMissing: return "未找到内置 cch-nethelper"
            case .badOutput: return "cch-nethelper 输出格式错误"
            case .mismatch: return "解析结果与请求的域名不一致"
            }
        }
    }

    public static func request(host: String, timeoutMs: Int = 5000) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["host": host, "timeout_ms": timeoutMs], options: [.sortedKeys])
    }

    /// Validates the helper's answer: same host, a public IPv4 literal.
    public static func parse(_ out: Data, host: String) throws -> Resolved {
        guard let obj = try? JSONSerialization.jsonObject(with: out) as? [String: Any],
              let ip = obj["ip"] as? String, IPv4.isLiteral(ip) else { throw Failure.badOutput }
        guard (obj["host"] as? String) == host else { throw Failure.mismatch }
        return Resolved(ip: ip, source: obj["source"] as? String ?? "")
    }

    public static func resolve(host: String, helper: URL?, timeoutMs: Int = 5000) throws -> Resolved {
        guard let helper else { throw Failure.helperMissing }
        let (status, out, err) = try ProxyProbe.runHelper(helper, args: ["resolve-dial-ip"],
                                                          stdin: try request(host: host, timeoutMs: timeoutMs),
                                                          timeout: TimeInterval(timeoutMs) / 1000 + 3)
        guard status == 0 else { throw NetHelperFailure(stderr: err, status: status) }
        return try parse(out, host: host)
    }
}

import Foundation

public enum AttachEnvironment {
    public static let names: Set<String> = [
        "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_AGENT_SDK_VERSION", "MAX_THINKING_TOKENS",
        "COLORTERM", "FORCE_COLOR", "NO_COLOR", "LANG", "LC_ALL", "LC_CTYPE",
    ]

    public static func allows(_ name: String) -> Bool {
        // Swift strings compare canonically equivalent scalars. Guestd compares these ASCII keys byte for byte.
        name.utf8.allSatisfy { $0 < 0x80 } && names.contains(name)
    }

    /// The guest ships only the C locales. A Mac value such as `zh_CN.UTF-8` makes bash and perl warn on every
    /// start, so it becomes `C.UTF-8` under the same name, which keeps the precedence between the three.
    public static func guestLocale(_ env: [String: String]) -> [String: String] {
        env.reduce(into: [:]) { result, item in
            let replace = ["LANG", "LC_ALL", "LC_CTYPE"].contains(item.key)
                && !["", "C", "POSIX"].contains(item.value)
            result[item.key] = replace ? "C.UTF-8" : item.value
        }
    }

    public static func isValid(_ env: [String: String]) -> Bool {
        env.count <= 16 && env.allSatisfy { allows($0.key) && !$0.value.utf8.contains(0) }
            && env.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count } <= 4096
    }
}

public enum AttachStdin: String, Codable, Equatable, Sendable {
    case pipe, null
}

public struct AttachV2: Equatable, Sendable {
    public enum Cwd: Equatable, Sendable {
        case host(String), guestPath(String), guestHome

        var fields: [String: String] {
            switch self {
            case .host(let path): return ["kind": "host", "path": path]
            case .guestPath(let path): return ["kind": "guest_path", "path": path]
            case .guestHome: return ["kind": "guest_home"]
            }
        }

        init?(fields: [String: String]) {
            if fields == ["kind": "guest_home"] { self = .guestHome; return }
            guard fields.count == 2, let path = fields["path"] else { return nil }
            switch fields["kind"] {
            case "host": self = .host(path)
            case "guest_path": self = .guestPath(path)
            default: return nil
            }
        }
    }

    public var cols: UInt16
    public var rows: UInt16
    public var tty: Bool
    public var stdin: AttachStdin?
    public var cwd: Cwd
    public var exec: [String]
    public var share: AttachShare
    public var requiredCaps: [String]
    public var env: [String: String]

    public init(cols: UInt16, rows: UInt16, tty: Bool, stdin: AttachStdin?, cwd: Cwd, exec: [String],
                share: AttachShare = .ask, requiredCaps: [String] = [], env: [String: String] = [:]) {
        self.cols = cols
        self.rows = rows
        self.tty = tty
        self.stdin = stdin
        self.cwd = cwd
        self.exec = exec
        self.share = share
        self.requiredCaps = requiredCaps
        self.env = env
    }

    public static let baseCaps = ["open2", "pty_pipe", "strict_cwd", "window_flow"]
    public static let requireCgroupReap = "require_cgroup_reap"

    public var isVersionProbe: Bool {
        !tty && stdin == .null && cwd == .guestHome && exec.count == 2 && exec.first == "claude"
            && ["--version", "-v"].contains(exec[1])
    }

    static func validExec(_ exec: [String], tty: Bool) -> Bool {
        (tty || !exec.isEmpty) && exec.first?.isEmpty != true && !exec.contains { $0.utf8.contains(0) }
    }
}

/// Codable normally ignores unknown fields. OPEN2 must reject misspelled or future wire fields.
struct WireKey: CodingKey {
    let stringValue: String
    init(stringValue: String) { self.stringValue = stringValue }
    var intValue: Int? { nil }
    init?(intValue: Int) { nil }

    static func check<K: CodingKey & CaseIterable>(_ decoder: Decoder, _ keys: K.Type) throws {
        let known = Set(K.allCases.map(\.stringValue))
        let actual = try decoder.container(keyedBy: Self.self).allKeys
        guard actual.allSatisfy({ known.contains($0.stringValue) }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown wire field"))
        }
    }
}

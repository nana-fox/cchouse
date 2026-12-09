import Foundation

extension PTYFrame {
    public static let maxInputFrame = 32 * 1024
    public static let maxInputCredit = 256 * 1024

    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: payload)
    }

    public struct Open2: Codable, Equatable, Sendable {
        public enum Cwd: Codable, Equatable, Sendable {
            case guestHome
            case guestPath(String)
            case hostPath(shareName: String, relativeComponents: [String], guestdBootID: String, generation: UInt64, samePath: Bool = false)

            private enum Keys: String, CodingKey, CaseIterable {
                case kind, path
                case shareName = "share_name", relativeComponents = "rel_components"
                case guestdBootID = "expected_guestd_boot_id", generation = "expected_share_generation"
                case samePath = "same_path"
            }

            public init(from decoder: Decoder) throws {
                try WireKey.check(decoder, Keys.self)
                let c = try decoder.container(keyedBy: Keys.self)
                switch (try c.decode(String.self, forKey: .kind), c.allKeys.count) {
                case ("guest_home", 1): self = .guestHome
                case ("guest_path", 2): self = .guestPath(try c.decode(String.self, forKey: .path))
                case ("host_path", 5), ("host_path", 6):
                    guard !c.contains(.path) else {
                        throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "invalid cwd")
                    }
                    self = .hostPath(shareName: try c.decode(String.self, forKey: .shareName),
                                     relativeComponents: try c.decode([String].self, forKey: .relativeComponents),
                                     guestdBootID: try c.decode(String.self, forKey: .guestdBootID),
                                     generation: try c.decode(UInt64.self, forKey: .generation),
                                     samePath: c.contains(.samePath) ? try c.decode(Bool.self, forKey: .samePath) : false)
                default: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "invalid cwd")
                }
                guard isValid else {
                    throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "invalid cwd")
                }
            }

            public func encode(to encoder: Encoder) throws {
                guard isValid else { throw FrameError.invalidPayload }
                var c = encoder.container(keyedBy: Keys.self)
                switch self {
                case .guestHome:
                    try c.encode("guest_home", forKey: .kind)
                case .guestPath(let path):
                    try c.encode("guest_path", forKey: .kind)
                    try c.encode(path, forKey: .path)
                case .hostPath(let name, let parts, let boot, let generation, let samePath):
                    try c.encode("host_path", forKey: .kind)
                    try c.encode(name, forKey: .shareName)
                    try c.encode(parts, forKey: .relativeComponents)
                    try c.encode(boot, forKey: .guestdBootID)
                    try c.encode(generation, forKey: .generation)
                    if samePath { try c.encode(true, forKey: .samePath) }
                }
            }

            private var isValid: Bool {
                switch self {
                case .guestHome: return true
                case .guestPath(let path): return AttachCwd.validAbsolutePath(path)
                case .hostPath(let name, let parts, let boot, _, _):
                    return AttachCwd.validComponent(name) && parts.allSatisfy(AttachCwd.validComponent) && !boot.isEmpty
                }
            }
        }

        public let cols: UInt16
        public let rows: UInt16
        public let cmd: [String]
        public let tty: Bool
        public let stdin: AttachStdin?
        public let cwd: Cwd
        public let requiredCaps: [String]
        public let env: [String: String]

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case cols, rows, cmd, tty, stdin, cwd, requiredCaps = "required_caps", env
        }

        public init(cols: UInt16, rows: UInt16, cmd: [String], tty: Bool, stdin: AttachStdin?, cwd: Cwd,
                    requiredCaps: [String], env: [String: String] = [:]) {
            self.cols = cols
            self.rows = rows
            self.cmd = cmd
            self.tty = tty
            self.stdin = stdin
            self.cwd = cwd
            self.requiredCaps = requiredCaps
            self.env = env
        }

        public init(from decoder: Decoder) throws {
            try WireKey.check(decoder, CodingKeys.self)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            cols = try c.decode(UInt16.self, forKey: .cols)
            rows = try c.decode(UInt16.self, forKey: .rows)
            cmd = try c.decode([String].self, forKey: .cmd)
            tty = try c.decode(Bool.self, forKey: .tty)
            stdin = c.contains(.stdin) ? try c.decode(AttachStdin.self, forKey: .stdin) : nil
            cwd = try c.decode(Cwd.self, forKey: .cwd)
            requiredCaps = try c.decode([String].self, forKey: .requiredCaps)
            env = c.contains(.env) ? try c.decode([String: String].self, forKey: .env) : [:]
            guard isValid else { throw FrameError.invalidPayload }
        }

        private var isValid: Bool {
            (tty ? stdin == nil && cols > 0 && rows > 0 : stdin != nil) &&
                AttachV2.validExec(cmd, tty: tty) && AttachEnvironment.isValid(env)
        }

        public func frame() throws -> PTYFrame {
            guard isValid else { throw FrameError.invalidPayload }
            return PTYFrame(.open2, try JSONEncoder().encode(self))
        }
    }

    public struct Opened: Codable, Equatable, Sendable {
        public let caps: [String]
        public let cgroupReap: Bool
        public let guestdBootID: String

        public init(caps: [String], cgroupReap: Bool, guestdBootID: String) {
            self.caps = caps
            self.cgroupReap = cgroupReap
            self.guestdBootID = guestdBootID
        }

        enum CodingKeys: String, CodingKey {
            case caps, cgroupReap = "cgroup_reap", guestdBootID = "guestd_boot_id"
        }

        public func supports(_ required: [String]) -> Bool {
            !guestdBootID.isEmpty && Set(required).isSubset(of: Set(caps)) &&
                (!required.contains(AttachV2.requireCgroupReap) || cgroupReap)
        }
    }

    public struct Window: Codable, Equatable, Sendable {
        public let bytes: UInt64
        public init(bytes: UInt64) { self.bytes = bytes }
    }

    public enum Signal: String, Codable, Sendable {
        case interrupt = "INT", terminate = "TERM", hangup = "HUP", quit = "QUIT"

        public func frame() -> PTYFrame { PTYFrame(.signal, Data("{\"sig\":\"\(rawValue)\"}".utf8)) }
    }

    public struct SignalPayload: Codable, Equatable, Sendable {
        public let sig: Signal
        public init(sig: Signal) { self.sig = sig }
    }

    public struct ErrorPayload: Codable, Equatable, Sendable {
        public let code: String?
        public let message: String
        public let exitCode: Int?

        public init(code: String?, message: String, exitCode: Int? = nil) {
            self.code = code
            self.message = message
            self.exitCode = exitCode
        }

        enum CodingKeys: String, CodingKey { case code, message, exitCode = "exit_code" }
    }
}

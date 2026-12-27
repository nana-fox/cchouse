import CCHCore
import Foundation

extension Command {
    public struct Invocation {
        public let command: Command
        public let accountOverride: AccountID?
        public let isVersionProbe: Bool
        private let tty: Bool
        private let stdin: AttachStdin?
        private let guestCwd: String?
        private let requiredCaps: [String]
        private let env: [String: String]

        public init(argv: [String], environment: [String: String], stdinIsTTY: Bool, stdoutIsTTY: Bool) throws {
            var args = ArraySlice(argv.dropFirst())
            let alias = (argv.first as NSString?)?.lastPathComponent == "cch-claude"
            var forcedTTY: Bool?, stdinOption: AttachStdin?, guestCwd: String?
            var requiredCaps: [String] = []
            if !alias {
                options: while let first = args.first {
                    switch first {
                    case "-t": forcedTTY = true
                    case "-T": forcedTTY = false
                    case "--stdin=pipe": stdinOption = .pipe
                    case "--stdin=null": stdinOption = .null
                    case "--guest-cwd":
                        args.removeFirst()
                        guard let path = args.first, !path.isEmpty else {
                            throw ParseError.invalidOption("--guest-cwd 需要环境内目录")
                        }
                        guestCwd = path
                    case "--require-cgroup-reap": requiredCaps = [AttachV2.requireCgroupReap]
                    default: break options
                    }
                    args.removeFirst()
                }
            }

            let command = alias ? .claude(Array(args)) : try Command.parse(Array(args)).get()
            self.command = command
            let isSession: Bool
            switch command {
            case .claude, .attach: isSession = true
            default: isSession = false
            }
            let envTTY: Bool?
            if isSession {
                switch environment["CCH_TTY"] {
                case nil: envTTY = nil
                case "0": envTTY = false
                case "1": envTTY = true
                default: throw ParseError.invalidOption("CCH_TTY 只能为 0 或 1")
                }
            } else {
                envTTY = nil
            }
            switch command {
            case .claude, .plugin(.on), .plugin(.off), .plugin(.use):
                if let raw = environment["CCH_ACCOUNT"], !raw.isEmpty {
                    guard let account = AccountID(raw) else { throw ParseError.invalidOption("CCH_ACCOUNT 不是有效的环境 ID") }
                    accountOverride = account
                } else {
                    accountOverride = nil
                }
            default:
                accountOverride = nil
            }
            if case .claude(let args) = command {
                isVersionProbe = args == ["--version"] || args == ["-v"]
            } else {
                isVersionProbe = false
            }
            let exec: [String]
            switch command {
            case .claude(let args): exec = ["claude"] + args
            case .attach(_, let command): exec = command
            default:
                guard forcedTTY == nil, stdinOption == nil, guestCwd == nil, requiredCaps.isEmpty else {
                    throw ParseError.invalidOption("顶层会话选项需要 claude 或 attach")
                }
                exec = []
            }
            let tty = !isVersionProbe && (forcedTTY ?? envTTY ?? (exec.isEmpty || (stdinIsTTY && stdoutIsTTY)))
            if case .attach = command, exec.isEmpty && !tty {
                throw ParseError.invalidOption("管道模式需要指定要运行的命令")
            }
            if tty && stdinOption != nil {
                throw ParseError.invalidOption("--stdin 只适用于管道模式")
            }
            let env = AttachEnvironment.guestLocale(environment.filter { AttachEnvironment.allows($0.key) })
            switch command {
            case .claude, .attach:
                guard AttachEnvironment.isValid(env) else { throw ParseError.invalidOption("会话环境变量超过限制或格式无效") }
            default: break
            }
            self.tty = tty
            self.stdin = tty ? nil : (isVersionProbe ? .null : stdinOption ?? (stdinIsTTY ? .null : .pipe))
            self.guestCwd = guestCwd
            self.requiredCaps = requiredCaps
            self.env = env
        }

        public func session(cols: Int, rows: Int, hostCwd: String, share: AttachShare = .ask) -> AttachV2? {
            let exec: [String]
            switch command {
            case .attach(_, let args): exec = args
            case .claude(let args): exec = ["claude"] + args
            default: return nil
            }
            let cwd: AttachV2.Cwd = isVersionProbe ? .guestHome : guestCwd.map(AttachV2.Cwd.guestPath) ?? .host(hostCwd)
            return AttachV2(cols: tty ? UInt16(min(max(cols, 1), 1000)) : 0,
                            rows: tty ? UInt16(min(max(rows, 1), 1000)) : 0,
                            tty: tty, stdin: stdin, cwd: cwd, exec: exec, share: share,
                            requiredCaps: requiredCaps, env: env)
        }
    }
}

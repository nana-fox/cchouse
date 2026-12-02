import CCHCore
import Foundation

/// `cch` command line → control.sock request.
public enum Command: Equatable {
    case help
    case list
    case start(AccountID)
    case stop(AccountID)
    case sshProxy(AccountID)
    /// `cch <account> [-- cmd args…]`; also `cch attach <account>` for names that collide with subcommands.
    case attach(AccountID, exec: [String])
    /// `cch use` prints the default account; `cch use <账号>` sets it (state.json `default_account`).
    case use(AccountID?)
    /// `cch claude [args…]`: claude in the default account's VM, in the current (shared) directory.
    case claude([String])

    public static let usage = """
    用法：
      cch <账号> [-- 命令 参数…]   打开该账号的终端（未开机会自动开机），当前目录若已共享则直接进入
      cch claude [参数…]           在默认账号里运行 claude（当前目录映射到 ~/share/…，参数与退出码原样透传）
      cch use [<账号>]             查看 / 设置默认账号（cch claude 的目标）
      cch list                     列出账号与状态
      cch start <账号>             开机
      cch stop <账号>              关机
      cch ssh-proxy <账号>         供 ssh ProxyCommand 使用的裸字节通道
      cch attach <账号>            同 cch <账号>（账号名与子命令重名时用，如 claude / use）

    SSH：ssh -o ProxyCommand='cch ssh-proxy <账号>' -o StrictHostKeyChecking=accept-new claude@cch-<账号>
    """

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case missingAccount(String), badAccount(String), unexpected(String)
        public var description: String {
            switch self {
            case .missingAccount(let c): return "cch \(c) 需要账号名"
            case .badAccount(let a): return "无效的账号名：\(a)（小写字母、数字或 -，最多 32 位）"
            case .unexpected(let a): return "多余的参数：\(a)"
            }
        }
    }

    public static func parse(_ args: [String]) -> Result<Command, ParseError> {
        guard let first = args.first else { return .success(.help) }
        let rest = Array(args.dropFirst())

        func account(_ cmd: String) -> Result<AccountID, ParseError> {
            guard let raw = rest.first else { return .failure(.missingAccount(cmd)) }
            guard let id = AccountID(raw) else { return .failure(.badAccount(raw)) }
            if rest.count > 1 { return .failure(.unexpected(rest[1])) }
            return .success(id)
        }

        switch first {
        case "-h", "--help", "help": return .success(.help)
        case "list", "ls":
            return rest.isEmpty ? .success(.list) : .failure(.unexpected(rest[0]))
        case "start": return account(first).map(Command.start)
        case "stop": return account(first).map(Command.stop)
        case "ssh-proxy": return account(first).map(Command.sshProxy)
        case "attach": return attach(rest, cmd: first)
        case "use":
            guard let raw = rest.first else { return .success(.use(nil)) }
            guard let id = AccountID(raw) else { return .failure(.badAccount(raw)) }
            return rest.count > 1 ? .failure(.unexpected(rest[1])) : .success(.use(id))
        case "claude":
            // Everything after `claude` is claude's (an optional leading `--` is dropped).
            return .success(.claude(rest.first == "--" ? Array(rest.dropFirst()) : rest))
        default: return attach(args, cmd: "attach")
        }
    }

    private static func attach(_ args: [String], cmd: String) -> Result<Command, ParseError> {
        guard let raw = args.first else { return .failure(.missingAccount(cmd)) }
        guard let id = AccountID(raw) else { return .failure(.badAccount(raw)) }
        var rest = Array(args.dropFirst())
        if rest.first == "--" { rest.removeFirst() } else if let x = rest.first { return .failure(.unexpected(x)) }
        return .success(.attach(id, exec: rest))
    }

    /// The first request line; `attach` carries the window size and the caller's host cwd.
    public func request(cols: Int, rows: Int, cwd: String?) -> ControlRequest? {
        switch self {
        case .help: return nil
        case .list: return .list
        case .start(let a): return .start(a)
        case .stop(let a): return .stop(a)
        case .sshProxy(let a): return .sshProxy(a)
        case .attach(let a, let exec):
            return .attach(a, cols: min(max(cols, 1), 1000), rows: min(max(rows, 1), 1000), cwd: cwd, exec: exec)
        case .use(let a?): return .setDefault(a)
        case .use(nil), .claude: return .getDefault
        }
    }

    /// `cch claude`'s second request, once the default account is known.
    public static func claudeAttach(_ account: AccountID, args: [String], cols: Int, rows: Int, cwd: String?) -> ControlRequest {
        Command.attach(account, exec: ["claude"] + args).request(cols: cols, rows: rows, cwd: cwd)!
    }
}

/// `CCHOUSE_HOME/run/control.sock` → `~/Library/Application Support/cchouse/run/control.sock` → `~/.cchouse/run/control.sock`.
public enum SocketLocator {
    public static func candidates(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        var out = [CCHPaths.resolve(environment: environment).controlSocket.path]
        if environment["CCHOUSE_HOME"] == nil {
            out.append(CCHPaths.convenienceRunLink.appendingPathComponent("control.sock").path)
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }
}

public enum ListFormat {
    public static func render(_ accounts: [AccountSummary]) -> String {
        if accounts.isEmpty { return "还没有账号。在 cchouse 里新建一个。" }
        let w = max(accounts.map { $0.id.count }.max() ?? 0, 2)
        return accounts.map { a in
            let name = a.displayName == a.id ? "" : "  \(a.displayName)"
            return a.id.padding(toLength: w, withPad: " ", startingAt: 0) + "  " + a.state.label + name
        }.joined(separator: "\n")
    }
}

/// How `cch` launches cchouse.app when it is not running.
public enum AppLauncher {
    public static let bundleID = "com.cchouse.app"

    /// `open` arguments. A custom `CCHOUSE_HOME` is passed through (`--env`), and `-n` starts a separate
    /// instance for it: without `-n`, `open` would just activate an instance serving another HOME.
    public static func openArguments(environment env: [String: String]) -> [String] {
        guard let home = env["CCHOUSE_HOME"], !home.isEmpty else { return ["-g", "-b", bundleID] }
        return ["-n", "-g", "--env", "CCHOUSE_HOME=\(home)", "-b", bundleID]
    }
}

/// Printed while an attach request is pending (booting, or the user must answer 允许访问文件夹？).
public enum AttachHint {
    public static let delay: Double = 2
    public static let waitingForApproval = "正在等待 cchouse…（账号开机中；若弹出「允许访问文件夹？」，请在 cchouse 窗口中确认，60 秒未确认将自动拒绝）"
    public static let unsharedCwd = "提示：当前目录未共享，将在客机家目录运行"

    /// Shown when a host cwd was sent but the app mapped it to no guest directory (not shared).
    public static func cwdNotice(sentCwd: String?, guestCwd: String?) -> String? {
        guard let sentCwd, !sentCwd.isEmpty, guestCwd == nil else { return nil }
        return unsharedCwd
    }
}

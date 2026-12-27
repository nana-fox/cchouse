import CCHCore
import Foundation

/// `cch` command line → control.sock request.
public enum Command: Equatable {
    case help
    case version
    case list
    case start(AccountID)
    case stop(AccountID)
    case sshProxy(AccountID)
    /// `cch <account> [-- cmd args…]`; also `cch attach <account>` for names that collide with subcommands.
    case attach(AccountID, exec: [String])
    /// `cch use` prints the default account; `cch use <账号 ID>` sets it (state.json `default_account`).
    case use(AccountID?)
    /// `cch claude [args…]`: claude in the default account's VM, in the current (shared) directory.
    case claude([String])
    case plugin(PluginCommand)

    public static let usage = """
    用法：
      cch <环境 ID> [-- 命令 参数…]  打开该环境的终端（未开机会自动开机），在当前目录运行
      cch claude [参数…]             在默认环境里运行 claude（参数与退出码原样透传）
      cch-claude [参数…]             直接运行 claude，可用 CCH_ACCOUNT 按次指定环境

    会话选项放在子命令前：-t 强制终端，-T 强制管道，--stdin=pipe 或 --stdin=null，
    --guest-cwd <环境内目录>。CCH_TTY=0 或 1 可设置默认模式。

    当前目录还没共享给该环境时，cch 会先问「共享并在这里运行？[Y/n]」：选 Y 记住并进入，
    选 n 则在环境的家目录（~）运行。家目录本身与存放密钥的目录不会从终端共享。

      cch use [<环境 ID>]            查看 / 设置默认环境（cch claude 的目标）
      cch list                       列出环境 ID 与状态
      cch start <环境 ID>            开机
      cch stop <环境 ID>             关机
      cch ssh-proxy <环境 ID>        供 ssh ProxyCommand 使用的裸字节通道
      cch attach <环境 ID>           同 cch <环境 ID>（环境 ID 与子命令重名时用，如 plugin / claude / use）
      cch --version                  显示版本号（别名 -v）
      cch --help                     显示帮助（别名 -h / help；也支持 <子命令> --help）

      cch plugin ls                  列出已安装扩展与各环境状态（也可用 cch p ls）
      cch plugin on <扩展> [-a <环境 ID>]   启用扩展并显示回环地址
      cch plugin off <扩展> [-a <环境 ID>]  停用扩展
      cch plugin use <扩展> [-a <环境 ID>] [--force]  为本机 Claude Code 配置扩展（--force 备份并替换已设置的本机地址）
      cch plugin unuse               还原本机 Claude Code 设置
      cch plugin add <本地包路径>    安装本地扩展包（.tar.gz）
      cch plugin rm <扩展>           从扩展库卸载

    SSH：ssh -o ProxyCommand='cch ssh-proxy <环境 ID>' -o StrictHostKeyChecking=accept-new claude@cch-<环境 ID>
    """

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case missingAccount(String), badAccount(String), unexpected(String), invalidOption(String)
        public var description: String {
            switch self {
            case .missingAccount(let c): return "cch \(c) 需要环境 ID（运行 cch list 查看）"
            case .badAccount(let a): return "无效的环境 ID：\(a)（小写字母、数字或 -，最多 32 位；运行 cch list 查看）"
            case .unexpected(let a): return "多余的参数：\(a)"
            case .invalidOption(let m): return m
            }
        }
    }

    public static func parse(_ args: [String]) -> Result<Command, ParseError> {
        guard let first = args.first else { return .success(.help) }
        let rest = Array(args.dropFirst())

        func isHelpFlag(_ arg: String) -> Bool { arg == "-h" || arg == "--help" }
        func rejectExtra(_ arg: String) -> Result<Command, ParseError> {
            arg.hasPrefix("-") ? .failure(.invalidOption("未知选项：\(arg)")) : .failure(.unexpected(arg))
        }

        func account(_ cmd: String) -> Result<AccountID, ParseError> {
            guard let raw = rest.first else { return .failure(.missingAccount(cmd)) }
            if raw.hasPrefix("-") { return .failure(.invalidOption("未知选项：\(raw)")) }
            guard let id = AccountID(raw) else { return .failure(.badAccount(raw)) }
            if rest.count > 1 {
                return rest[1].hasPrefix("-") ? .failure(.invalidOption("未知选项：\(rest[1])")) : .failure(.unexpected(rest[1]))
            }
            return .success(id)
        }

        switch first {
        case "-h", "--help":
            return .success(.help)
        case "help":
            if rest.first == "plugin" || rest.first == "p" {
                return rest.count == 1 ? .success(.plugin(.help)) : rejectExtra(rest[1])
            }
            return .success(.help)
        case "-v", "--version":
            if rest.first.map(isHelpFlag) == true && rest.count == 1 { return .success(.help) }
            return rest.isEmpty ? .success(.version) : rejectExtra(rest[0])
        case "list", "ls":
            if rest.first.map(isHelpFlag) == true && rest.count == 1 { return .success(.help) }
            return rest.isEmpty ? .success(.list) : rejectExtra(rest[0])
        case "start":
            if rest.first.map(isHelpFlag) == true && rest.count == 1 { return .success(.help) }
            return account(first).map(Command.start)
        case "stop":
            if rest.first.map(isHelpFlag) == true && rest.count == 1 { return .success(.help) }
            return account(first).map(Command.stop)
        case "ssh-proxy":
            if rest.first.map(isHelpFlag) == true && rest.count == 1 { return .success(.help) }
            return account(first).map(Command.sshProxy)
        case "attach":
            if rest.first.map(isHelpFlag) == true && rest.count == 1 { return .success(.help) }
            return attach(rest, cmd: first)
        case "use":
            if rest.first.map(isHelpFlag) == true && rest.count == 1 { return .success(.help) }
            guard let raw = rest.first else { return .success(.use(nil)) }
            if raw.hasPrefix("-") { return .failure(.invalidOption("未知选项：\(raw)")) }
            guard let id = AccountID(raw) else { return .failure(.badAccount(raw)) }
            return rest.count > 1 ? rejectExtra(rest[1]) : .success(.use(id))
        case "claude":
            return .success(.claude(rest))
        case "plugin", "p":
            return PluginCommand.parse(rest).map(Command.plugin)
        default:
            if first.hasPrefix("-") { return .failure(.invalidOption("未知选项：\(first)")) }
            return attach(args, cmd: "attach")
        }
    }

    private static func attach(_ args: [String], cmd: String) -> Result<Command, ParseError> {
        guard let raw = args.first else { return .failure(.missingAccount(cmd)) }
        if raw.hasPrefix("-") { return .failure(.invalidOption("未知选项：\(raw)")) }
        guard let id = AccountID(raw) else { return .failure(.badAccount(raw)) }
        var rest = Array(args.dropFirst())
        if rest.first == "--" { rest.removeFirst() } else if let x = rest.first {
            return x.hasPrefix("-") ? .failure(.invalidOption("未知选项：\(x)")) : .failure(.unexpected(x))
        }
        return .success(.attach(id, exec: rest))
    }

    /// The first request line for account commands. Plugin commands build their requests separately
    /// with the caller's working directory and account selection.
    public func request(cols: Int, rows: Int, cwd: String?, share: AttachShare = .ask) -> ControlRequest? {
        switch self {
        case .help, .version, .plugin: return nil
        case .list: return .list
        case .start(let a): return .start(a)
        case .stop(let a): return .stop(a)
        case .sshProxy(let a): return .sshProxy(a)
        case .attach(let a, let exec):
            return .attach(a, cols: min(max(cols, 1), 1000), rows: min(max(rows, 1), 1000),
                           cwd: share == .skip ? nil : cwd, exec: exec, share: share)
        case .use(let a?): return .setDefault(a)
        case .use(nil), .claude: return .getDefault
        }
    }

    /// `cch claude`'s second request, once the default account is known.
    public static func claudeAttach(_ account: AccountID, args: [String], cols: Int, rows: Int, cwd: String?,
                                    share: AttachShare = .ask) -> ControlRequest {
        Command.attach(account, exec: ["claude"] + args).request(cols: cols, rows: rows, cwd: cwd, share: share)!
    }
}

/// `CCHOUSE_HOME/run/control.sock` → `~/Library/Application Support/cchouse/run/control.sock` → `~/.cchouse/run/control.sock`.
/// A dev `cch` only ever tries its own root (`cchouse-dev/`): `~/.cchouse/run` belongs to the release.
public enum SocketLocator {
    public static func candidates(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  devBuild: Bool = DevBuild.current) -> [String] {
        var out = [CCHPaths.resolve(environment: environment, devBuild: devBuild).controlSocket.path]
        if environment["CCHOUSE_HOME"] == nil && !devBuild {
            out.append(CCHPaths.convenienceRunLink.appendingPathComponent("control.sock").path)
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }
}

public enum CLIVersion {
    public static func current(executablePath: String? = Bundle.main.executableURL?.resolvingSymlinksInPath().path) -> String {
        resolve(executablePath: executablePath)
    }

    public static func resolve(executablePath: String?) -> String {
        if let app = executablePath.flatMap(DevBuild.hostApp(ofExecutable:)),
           let data = FileManager.default.contents(atPath: app + "/Contents/Info.plist"),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let short = plist["CFBundleShortVersionString"] as? String, !short.isEmpty {
            if let build = plist["CFBundleVersion"] as? String, !build.isEmpty {
                return "cch \(short) (\(build))"
            }
            return "cch \(short)"
        }
        return "cch dev"
    }
}

public enum ListFormat {
    public static func render(_ accounts: [AccountSummary], defaultAccount: String? = nil) -> String {
        if accounts.isEmpty { return DefaultAccountHint.noAccounts }
        let w = max(accounts.map { $0.id.count }.max() ?? 0, 2)
        return accounts.map { a in
            let name = a.displayName == a.id ? "" : "  \(a.displayName)"
            let label = switch a.lifecycle {
            case "starting": "启动中"
            case "stopping": "关机中"
            default: a.state.label
            }
            let mark = a.id == defaultAccount ? "（默认）" : ""
            return a.id.padding(toLength: w, withPad: " ", startingAt: 0) + "  " + label + name + mark
        }.joined(separator: "\n")
    }
}

public enum UseFormat {
    public static func show(account: String, displayName: String?) -> String {
        let suffix = (displayName ?? account) == account ? "" : "（\(displayName ?? "")）"
        return "默认环境：\(account)\(suffix)"
    }

    public static func set(account: String, displayName: String?) -> String {
        if let displayName, displayName != account {
            return "已将 \(account)（\(displayName)）设为默认环境（cch claude）"
        }
        return "已将 \(account) 设为默认环境（cch claude）"
    }
}

/// Guidance when `get_default` returns no default account (Issue #16: distinguish 0 accounts from unset default).
public enum DefaultAccountHint {
    public static let noAccounts = "还没有环境。请先打开 cchouse 完成准备并创建第一个环境。"

    public static func forClaude(accountCount: Int?) -> String {
        if accountCount == 0 { return noAccounts }
        return "尚未设置默认环境：先运行 cch use <环境 ID>（运行 cch list 查看），或在 cchouse 环境菜单点「设为命令行默认环境」。"
    }

    public static func forUse(accountCount: Int?) -> String {
        if accountCount == 0 { return noAccounts }
        return "尚未设置默认环境。用 cch use <环境 ID> 设置（运行 cch list 查看）。"
    }
}

/// Output line for `cch start <账号 ID>` (Issue #27: offline accounts must not be reported as 「在线」).
public enum StartFormat {
    public static func render(id: AccountID, state: AccountPhase?) -> String {
        switch state {
        case .online: return "\(id.rawValue) 在线"
        case .offline: return "\(id.rawValue) 已启动 · \(AccountPhase.offline.label)"
        case .pausedDisconnected: return "\(id.rawValue) \(AccountPhase.pausedDisconnected.label)"
        case .stopped, nil: return "\(id.rawValue) 已开机"
        }
    }
}

/// How `cch` launches cchouse.app when it is not running.
public enum AppLauncher {
    public static let bundleID = "com.cchouse.app"

    /// Tells the app it was started from a terminal: it then stays in the background (no window, no
    /// focus change) instead of taking over the screen while the user is typing.
    public static let backgroundFlag = "CCH_LAUNCHED_BY_CLI=1"

    /// `open` arguments (`-g`: don't bring it forward). A custom `CCHOUSE_HOME` is passed through
    /// (`--env`), and `-n` starts a separate instance for it: without `-n`, `open` would just activate
    /// an instance serving another HOME. A `cch` inside an app bundle launches that very bundle
    /// (`-a`), so a dev build's `cch` never starts the installed release (or the other way round).
    public static func openArguments(environment env: [String: String], executablePath: String? = nil) -> [String] {
        let target = executablePath.flatMap(hostApp(ofExecutable:)).map { ["-a", $0] } ?? ["-b", bundleID]
        guard let home = env["CCHOUSE_HOME"], !home.isEmpty else { return ["-g", "--env", backgroundFlag] + target }
        return ["-n", "-g", "--env", "CCHOUSE_HOME=\(home)", "--env", backgroundFlag] + target
    }

    public static func hostApp(ofExecutable path: String) -> String? { DevBuild.hostApp(ofExecutable: path) }
}

/// Printed while an attach request is pending (the account is booting).
public enum AttachHint {
    public static let delay: Double = 2
    public static let waitingForBoot = "正在启动环境…"
    public static let unsharedCwd = "提示：当前目录未共享，已在环境的家目录（~）运行"

    /// What to print before the session: the app's own explanation, or (older app) the generic one
    /// when a host cwd was sent but mapped to no guest directory.
    public static func cwdNotice(sentCwd: String?, guestCwd: String?, serverNotice: String? = nil) -> String? {
        if let serverNotice, !serverNotice.isEmpty { return serverNotice }
        guard let sentCwd, !sentCwd.isEmpty, guestCwd == nil else { return nil }
        return unsharedCwd
    }
}

/// 「共享当前目录？[Y/n]」, asked by `cch` itself in the user's terminal (no app window, no timeout).
public enum SharePrompt {
    public static func reply(_ line: String?, identity: FolderIdentity, readOnly: Bool = false) -> AttachShare {
        accepts(line) ? .allow(identity, readOnly: readOnly) : .skip
    }

    public static func question(path: String, account: String, readOnly: Bool = false,
                                interruptWarning: Bool = false) -> String {
        let access = readOnly ? "只能读取，不能修改" : "可以读写"
        let warning = interruptWarning ? AttachCwd.interruptWarning + "\n" : ""
        return "当前目录 \(path) 还没有共享给 \(account)。共享后环境\(access)这个文件夹（之后不再询问）。\n\(warning)共享并在这里运行？[Y/n] "
    }

    /// Enter / y / yes / 是 / 好 → share; anything else (n, EOF, Ctrl-D) → don't.
    public static func accepts(_ line: String?) -> Bool {
        guard let line else { return false }
        let a = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["", "y", "yes", "是", "好", "共享"].contains(a)
    }

    /// No terminal to ask in (pipes, scripts, CI): nothing is shared, and the run stops.
    public static func nonInteractive(path: String, account: String) -> String {
        "当前目录 \(path) 还没有共享给 \(account)，而这里不是交互式终端，无法确认。请在终端进入该目录，运行 cch attach \(account) 确认共享，或先在 cchouse 的「文件夹访问」里添加。"
    }
}

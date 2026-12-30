import CCHCore
import Darwin

public enum PluginCommand: Equatable {
    case help
    case list
    case on(String, accountFlag: String?)
    case off(String, accountFlag: String?)
    /// `force` backs up and replaces a local address already set in the host settings.
    case use(String, accountFlag: String?, force: Bool = false)
    case unuse
    case add(path: String)
    case remove(String)

    public static let usage = """
    用法：
      cch plugin ls                                   列出已安装扩展与各环境状态（也可用 cch p ls）
      cch plugin on <扩展> [-a <环境 ID>]             启用扩展并显示回环地址（-a 可放在扩展前或后）
      cch plugin off <扩展> [-a <环境 ID>]            停用扩展
      cch plugin use <扩展> [-a <环境 ID>] [--force]  测试并接入本机 Claude Code，新接入或切换时会发一条短消息，可能计费（--force 备份并替换已设置的本机地址）
        保留兼容的本机模型选择。可在 Claude Code 用 /model 改选。
      cch plugin unuse                                还原本机 Claude Code 设置
      cch plugin add <本地包路径>                     安装本地扩展包（.tar.gz）
      cch plugin rm <扩展>                            从扩展库卸载
      cch plugin --help                               显示扩展帮助

    说明：可用 -a <环境 ID> 或环境变量 CCH_ACCOUNT 指定环境（运行 cch list 查看环境 ID）。
    如存在名为 plugin 或 p 的环境，请使用 cch attach plugin / cch attach p。
    """

    private enum Verb: String {
        case ls, on, off, use, unuse, add, rm
    }

    private static let availableVerbs = "ls / on / off / use / unuse / add / rm"

    static func parse(_ args: [String]) -> Result<Self, Command.ParseError> {
        guard let raw = args.first else { return .success(.help) }
        if raw == "-h" || raw == "--help" { return .success(.help) }
        if raw == "help" {
            if args.count == 1 { return .success(.help) }
            if args.count == 2, Verb(rawValue: args[1]) != nil { return .success(.help) }
            if args.count == 2 {
                return .failure(.invalidOption("未知的扩展子命令：\(args[1])（可用：\(availableVerbs)）"))
            }
            return .failure(.unexpected(args[2]))
        }
        guard let verb = Verb(rawValue: raw) else {
            if raw.hasPrefix("-") { return .failure(.invalidOption("未知选项：\(raw)")) }
            return .failure(.invalidOption("未知的扩展子命令：\(raw)（可用：\(availableVerbs)）"))
        }
        let parameters = Array(args.dropFirst())
        if parameters.contains("-h") || parameters.contains("--help") {
            return .success(.help)
        }
        switch verb {
        case .ls, .unuse:
            if let extra = parameters.first { return .failure(.unexpected(extra)) }
            return .success(verb == .ls ? .list : .unuse)
        case .add:
            guard let path = parameters.first, !path.isEmpty, !path.hasPrefix("-") else {
                return .failure(.invalidOption("cch plugin add 需要本地包路径"))
            }
            if parameters.count > 1 { return .failure(.unexpected(parameters[1])) }
            return .success(.add(path: path))
        case .rm:
            guard let id = parameters.first, PluginRules.validID(id) else {
                return .failure(.invalidOption("cch plugin \(raw) 需要有效的扩展 ID（小写字母、数字或 -，最多 27 位）"))
            }
            if parameters.count > 1 { return .failure(.unexpected(parameters[1])) }
            return .success(.remove(id))
        case .on, .off, .use:
            var pluginID: String?
            var accountFlag: String?
            var force = false
            var rest = parameters[...]
            while let token = rest.popFirst() {
                if token == "--force" {
                    guard verb == .use, !force else { return .failure(.unexpected(token)) }
                    force = true
                    continue
                }
                if token == "-a" {
                    guard accountFlag == nil else { return .failure(.unexpected(token)) }
                    guard let account = rest.popFirst() else { return .failure(.missingAccount("plugin \(raw) -a")) }
                    guard AccountID.isValid(account) else { return .failure(.badAccount(account)) }
                    accountFlag = account
                    continue
                }
                if token.hasPrefix("-") {
                    return .failure(.unexpected(token))
                }
                guard pluginID == nil else { return .failure(.unexpected(token)) }
                guard PluginRules.validID(token) else {
                    return .failure(.invalidOption("cch plugin \(raw) 需要有效的扩展 ID（小写字母、数字或 -，最多 27 位）"))
                }
                pluginID = token
            }
            guard let id = pluginID else {
                return .failure(.invalidOption("cch plugin \(raw) 需要有效的扩展 ID（小写字母、数字或 -，最多 27 位）"))
            }
            if verb == .use { return .success(.use(id, accountFlag: accountFlag, force: force)) }
            return .success(verb == .on ? .on(id, accountFlag: accountFlag) : .off(id, accountFlag: accountFlag))
        }
    }

    public func request(cwd: String, envAccount: String?) throws -> ControlRequest {
        switch self {
        case .help:
            throw Command.ParseError.invalidOption("请使用 cch plugin --help 查看用法")
        case .list: return .pluginList
        case .on(let id, let flag): return .pluginOn(id, .init(accountFlag: flag, envAccount: envAccount))
        case .off(let id, let flag): return .pluginOff(id, .init(accountFlag: flag, envAccount: envAccount))
        case .use(let id, let flag, let force):
            return .pluginUse(id, .init(accountFlag: flag, envAccount: envAccount),
                              replaceLoopback: force ? PluginHostActivation.anyLoopback : nil)
        case .unuse: return .pluginUnuse
        case .remove(let id): return .pluginRemove(id)
        case .add(let path):
            var absolute = path
            if !path.hasPrefix("/") {
                guard cwd.hasPrefix("/") else { throw ClientError.io("无法取得当前目录，请传入本地包的绝对路径") }
                // Preserve the supplied path components for the host's open and archive verification.
                absolute = (cwd.hasSuffix("/") ? cwd : cwd + "/") + path
            }
            guard !path.isEmpty, absolute.utf8.count < 4096, !absolute.utf8.contains(0) else {
                throw Command.ParseError.invalidOption("本地包路径无效或过长")
            }
            return .pluginAdd(path: absolute)
        }
    }

    public func render(_ response: ControlResponse.Parsed) throws -> String {
        let invalid = ClientError.io("cchouse 返回了无效的扩展响应")
        switch self {
        case .help:
            return Self.usage
        case .list:
            guard let plugins = response.plugins else { throw invalid }
            if plugins.isEmpty { return "还没有安装扩展。" }
            return plugins.flatMap { plugin in
                let heading = "\(plugin.id)  \(plugin.name)  \(plugin.version)  \(plugin.source.cliLabel)  \(plugin.state.cliLabel)"
                return [heading] + plugin.accounts.map {
                    let intent = $0.enabled ? "已启用" : "未启用"
                    // Older hosts only checked the recorded credential, even while the VM was off.
                    let ownership = $0.ownership ?? ($0.active ? .unknown : .unconfigured)
                    let status = ownership.status($0.runtimeAvailability ?? .unavailable)
                    return "  \($0.account.rawValue)  \(intent)  \($0.state.cliLabel)" + (status.map { "  " + $0 } ?? "")
                }
            }.joined(separator: "\n")
        case .on(let id, _):
            guard response.plugin == id, let account = response.account.flatMap(AccountID.init),
                  let state = response.pluginState, response.host == "127.0.0.1",
                  let port = response.port, port > 0, let listening = response.listening else { throw invalid }
            let listener = listening ? "" : "（当前未监听）"
            return "\(account.rawValue)  \(id)  \(state.cliLabel)  127.0.0.1:\(port)\(listener)"
        case .off(let id, _):
            guard response.plugin == id, let account = response.account.flatMap(AccountID.init),
                  response.pluginState == .stopped else { throw invalid }
            return "\(account.rawValue) 的 \(id) 已停用"
        case .use(let id, _, _):
            guard response.plugin == id, let account = response.account.flatMap(AccountID.init),
                  let waiting = response.waitingForVM else { throw invalid }
            let notice = waiting ? "（开机后生效）" : ""
            var lines = ["本机 Claude Code 已配置为使用 \(account.rawValue) 的 \(id)\(notice)"]
            switch response.modelAction {
            case .preserved: lines.append("已保留本机模型选择")
            case .initialized: lines.append("已设置初始模型，可在 Claude Code 用 /model 更改")
            case nil: break
            }
            if let replaced = response.replacedLoopback {
                lines.append("已备份原 \(PluginHostActivation.Key.baseURL.rawValue)=\(replaced)，运行 cch plugin unuse 或停止使用时自动还原")
            }
            // An App without the field stashes nothing.
            if let stashed = response.stashedHostKeys, !stashed.isEmpty {
                lines.append("已暂存 \(stashed.count) 项模型设置，停止使用时自动还原：\(stashed.joined(separator: "、"))")
            }
            return lines.joined(separator: "\n")
        case .unuse:
            guard let keptKeys = response.keptHostKeys else { throw invalid }
            return Self.unuseOutput(keptKeys: keptKeys)
        case .add:
            guard let id = response.plugin, PluginRules.validID(id), let version = response.version else { throw invalid }
            return "已安装本地扩展 \(id) \(version)"
        case .remove(let id):
            guard response.plugin == id else { throw invalid }
            if let pending = response.pendingAccounts {
                let accounts = pending.map(\.rawValue).joined(separator: "、")
                return "\(id) 正在移除。待清理环境：\(accounts)。修复这些环境的扩展设置后将继续卸载。"
            }
            return "已卸载 \(id)"
        }
    }

    public static func unuseOutput(keptKeys: [String]) -> String {
        let summary = "本机 Claude Code 扩展已取消使用"
        guard !keptKeys.isEmpty else { return summary }
        return summary + "\n已被手动修改，未还原：\(keptKeys.joined(separator: "、"))"
    }

    public static func describeAddError(path: String, serverMessage: String, code: String?) -> String {
        guard code == PluginControlError.invalid.rawValue else { return serverMessage }
        var info = stat()
        if lstat(path, &info) != 0 {
            switch errno {
            case ENOENT, ENOTDIR: return "找不到本地扩展包：\(path)"
            case EACCES: return "无权限读取本地扩展包：\(path)"
            default: return serverMessage
            }
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return "指定路径是文件夹，请传入 .tar.gz 扩展包文件：\(path)"
        case S_IFLNK: return "不支持通过符号链接安装本地扩展包，请传入实际文件路径：\(path)"
        case S_IFREG:
            if info.st_size == 0 { return "本地扩展包为空文件，请检查后重试：\(path)" }
            return "本地扩展包格式无效或已损坏（需要有效的 .tar.gz 扩展包）：\(path)"
        default:
            return "指定路径不是普通文件，请传入 .tar.gz 扩展包文件：\(path)"
        }
    }

    public static func shellWarning(environment: [String: String]) -> String? {
        let connection = PluginHostActivation.Key.allCases.map(\.rawValue).filter { environment[$0] != nil }
        let models = environment.keys.filter(PluginHostActivation.StashKey.isEnvName).sorted()
        guard !connection.isEmpty || !models.isEmpty else { return nil }
        var effects = ["启动环境可能覆盖设置"]
        if !models.isEmpty { effects.append("其中模型相关变量会绕过已暂存的设置") }
        if environment[PluginHostActivation.Key.apiKey.rawValue] != nil {
            effects.append("ANTHROPIC_API_KEY 也可能与新令牌冲突")
        }
        return "当前 shell 已设置 \((connection + models).joined(separator: "、"))。\(effects.joined(separator: "；"))。"
    }
}

private extension PluginSummary.Source {
    var cliLabel: String {
        switch self {
        case .official: return "官方"
        case .local: return "本地"
        }
    }
}

private extension PluginSummary.State {
    var cliLabel: String {
        switch self {
        case .installed: return "已安装"
        case .removing: return "移除中"
        }
    }
}

private extension PluginPhase {
    var cliLabel: String {
        switch self {
        case .removing: return "移除中"
        case .settingsUnreadable: return "扩展设置无法读取"
        case .notAllowed: return "需绑定独立网络"
        case .paused: return AccountPhase.pausedDisconnected.label
        case .stopped: return "未启动"
        case .waitingVM: return "开机后启动"
        case .starting: return "启动中"
        case .restartRequired: return "重启环境后可用"
        case .storeUnavailable: return "扩展存储异常"
        case .unsupported: return "不支持"
        case .portInUse: return "端口被占用"
        case .failed: return "启动失败"
        case .unavailable: return "暂不可用"
        case .running: return "运行中"
        }
    }
}

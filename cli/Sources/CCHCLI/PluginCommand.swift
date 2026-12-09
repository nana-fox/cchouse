import CCHCore

public enum PluginCommand: Equatable {
    case list
    case on(String, accountFlag: String?)
    case off(String, accountFlag: String?)
    case add(path: String)
    case remove(String)

    private enum Verb: String {
        case ls, on, off, add, rm
    }

    /// A nil result leaves `plugin` and `p` available as account names.
    static func parse(_ args: [String]) -> Result<Self, Command.ParseError>? {
        guard let raw = args.first, let verb = Verb(rawValue: raw) else { return nil }
        let parameters = Array(args.dropFirst())
        switch verb {
        case .ls:
            if let extra = parameters.first { return .failure(.unexpected(extra)) }
            return .success(.list)
        case .add:
            guard let path = parameters.first, !path.isEmpty, !path.hasPrefix("-") else {
                return .failure(.invalidOption("cch plugin add 需要本地包路径"))
            }
            if parameters.count > 1 { return .failure(.unexpected(parameters[1])) }
            return .success(.add(path: path))
        case .on, .off, .rm:
            guard let id = parameters.first, AccountID.isValid(id) else {
                return .failure(.invalidOption("cch plugin \(raw) 需要有效的扩展 ID（小写字母、数字或 -，最多 32 位）"))
            }
            if verb == .rm {
                if parameters.count > 1 { return .failure(.unexpected(parameters[1])) }
                return .success(.remove(id))
            }
            var accountFlag: String?
            if parameters.count > 1 {
                guard parameters[1] == "-a" else { return .failure(.unexpected(parameters[1])) }
                guard parameters.count > 2 else { return .failure(.missingAccount("plugin \(raw) -a")) }
                guard AccountID.isValid(parameters[2]) else { return .failure(.badAccount(parameters[2])) }
                if parameters.count > 3 { return .failure(.unexpected(parameters[3])) }
                accountFlag = parameters[2]
            }
            return .success(verb == .on ? .on(id, accountFlag: accountFlag) : .off(id, accountFlag: accountFlag))
        }
    }

    public func request(cwd: String, envAccount: String?) throws -> ControlRequest {
        switch self {
        case .list: return .pluginList
        case .on(let id, let flag): return .pluginOn(id, .init(accountFlag: flag, envAccount: envAccount))
        case .off(let id, let flag): return .pluginOff(id, .init(accountFlag: flag, envAccount: envAccount))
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
        case .list:
            guard let plugins = response.plugins else { throw invalid }
            if plugins.isEmpty { return "还没有安装扩展。" }
            return plugins.flatMap { plugin in
                let heading = "\(plugin.id)  \(plugin.name)  \(plugin.version)  \(plugin.source.rawValue)  \(plugin.state.rawValue)"
                return [heading] + plugin.accounts.map {
                    let intent = $0.enabled ? "已启用" : "未启用"
                    return "  \($0.account.rawValue)  \(intent)  \($0.state.rawValue)"
                }
            }.joined(separator: "\n")
        case .on(let id, _):
            guard response.plugin == id, let account = response.account.flatMap(AccountID.init),
                  let state = response.pluginState, response.host == "127.0.0.1",
                  let port = response.port, port > 0, let listening = response.listening else { throw invalid }
            let listener = listening ? "" : "（当前未监听）"
            return "\(account.rawValue)  \(id)  \(state.rawValue)  127.0.0.1:\(port)\(listener)"
        case .off(let id, _):
            guard response.plugin == id, let account = response.account.flatMap(AccountID.init),
                  response.pluginState == .stopped else { throw invalid }
            return "\(account.rawValue) 的 \(id) 已停用"
        case .add:
            guard let id = response.plugin, AccountID.isValid(id), let version = response.version else { throw invalid }
            return "已安装本地扩展 \(id) \(version)"
        case .remove(let id):
            guard response.plugin == id else { throw invalid }
            if let pending = response.pendingAccounts {
                let accounts = pending.map(\.rawValue).joined(separator: "、")
                return "\(id) 正在移除。待清理账号：\(accounts)。修复这些账号的扩展设置后将继续卸载。"
            }
            return "已卸载 \(id)"
        }
    }
}

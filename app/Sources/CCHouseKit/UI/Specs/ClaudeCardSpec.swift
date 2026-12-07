import CCHCore

/// 概览「Claude 账号」card state (docs/ux/README.md「概览 Claude 卡片」). Claude Code wins; a
/// claude.ai browser session is only shown while the account runs, never on a stopped account
/// whose cached status survives until the next boot.
struct ClaudeCardSpec: Equatable {
    enum Body: Equatable {
        /// One 13.5pt `ink2` line: offline hint, 已关机, 未登录, 正在读取… or the read error.
        case note(String)
        /// Claude Code account: email, plan capsule, quota bars and timestamp.
        case account
        /// 16pt semibold `ink`, with nothing else beside it.
        case browserSession
    }

    static let offlineHint = "绑定节点后可登录"
    static let stopped = "已关机"
    static let loggedOut = "未登录"
    static let loading = "正在读取…"
    static let browserSession = "已在浏览器登录"

    let body: Body
    /// The primary 登录 button, which also boots a stopped account.
    let login: Bool

    static func derive(status: ClaudeStatus?, vmState: AccountRuntime.VMState, mode: NetworkMode,
                       needsBinding: Bool, loadError: String?) -> Self {
        if mode == .offline || needsBinding { return .init(body: .note(offlineHint), login: false) }
        if status?.loggedIn == true { return .init(body: .account, login: false) }
        switch vmState {
        case .stopped:
            return .init(body: .note(stopped), login: true)
        case .running:
            guard let status else { return .init(body: .note(loadError ?? loading), login: false) }
            if status.browserLoggedIn { return .init(body: .browserSession, login: false) }
            return .init(body: .note(loggedOut), login: true)
        case .starting, .stopping:
            return .init(body: .note(stopped), login: status?.loggedIn == false)
        }
    }

    /// The card's main line, as the L2 matrix records it.
    var text: String {
        switch body {
        case .note(let text): return text
        case .account: return "Claude Code 账号"
        case .browserSession: return Self.browserSession
        }
    }
}

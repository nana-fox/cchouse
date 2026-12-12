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
        /// The browser's account email (or 已在浏览器登录 without one) plus an optional plan capsule;
        /// never quota bars, a timestamp or a button.
        case browserSession
    }

    static let offlineHint = "绑定网络后可登录"
    static let stopped = "已关机"
    static let loggedOut = "未登录"
    static let loading = "正在读取…"
    static let browserSession = "已在浏览器登录"
    static let loginTitle = "登录"
    static let startAndLoginTitle = "启动并登录"

    let body: Body
    /// The primary 登录 / 启动并登录 button, which also boots a stopped account.
    let login: Bool
    /// Button title when `login` is true (`启动并登录` while stopped, `登录` while running).
    var loginActionTitle: String? = nil
    /// Set only for `.browserSession`, from the guestd snapshot (#169).
    var browserEmail: String? = nil
    var browserPlan: String? = nil

    static func derive(status: ClaudeStatus?, vmState: AccountRuntime.VMState, mode: NetworkMode,
                       needsBinding: Bool, loadError: String?) -> Self {
        if mode == .offline || needsBinding { return .init(body: .note(offlineHint), login: false) }
        if status?.loggedIn == true { return .init(body: .account, login: false) }
        switch vmState {
        case .stopped:
            return .init(body: .note(stopped), login: true, loginActionTitle: startAndLoginTitle)
        case .running:
            guard let status else { return .init(body: .note(loadError ?? loading), login: false) }
            if status.browserLoggedIn {
                return .init(body: .browserSession, login: false,
                             browserEmail: status.browserEmail, browserPlan: status.browserPlan)
            }
            return .init(body: .note(loggedOut), login: true, loginActionTitle: loginTitle)
        case .starting, .stopping:
            let showsLogin = status?.loggedIn == false
            return .init(body: .note(stopped), login: showsLogin, loginActionTitle: showsLogin ? startAndLoginTitle : nil)
        }
    }

    /// The card's main line, as the L2 matrix records it.
    var text: String {
        switch body {
        case .note(let text): return text
        case .account: return "Claude Code 账号"
        case .browserSession: return browserEmail ?? Self.browserSession
        }
    }

    /// The browser session's header note: 已在浏览器登录 moves up there once the email takes the main line.
    /// (A Claude Code account's header is its 刚刚更新 timestamp, drawn by the view.)
    var header: String? {
        body == .browserSession && browserEmail != nil ? Self.browserSession : nil
    }

    /// The browser session's plan capsule; `Free` is shown like any other plan, an unknown plan never is.
    var badge: String? {
        body == .browserSession ? browserPlan : nil
    }
}

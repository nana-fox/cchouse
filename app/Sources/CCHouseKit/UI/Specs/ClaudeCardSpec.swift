import CCHCore

/// 概览「Claude Code 账号」card state (docs/ux/README.md「概览 Claude 卡片」). Claude Code wins; a
/// claude.ai browser session is only shown while the account runs, never on a stopped account
/// whose cached status survives until the next boot.
struct ClaudeCardSpec: Equatable {
    enum Body: Equatable {
        /// One 13.5pt `ink2` line: offline hint, power progress, 已关机, 未登录, 正在读取… or the read error.
        case note(String)
        /// Claude Code account: only the fields the CLI actually returned.
        case account
        /// The browser's account email (or 已在浏览器登录 without one) plus an optional plan capsule;
        /// never quota bars, a timestamp or a button.
        case browserSession
    }

    static let offlineHint = "绑定网络后可登录"
    static let stopped = "已关机"
    static let loggedOut = "未登录"
    static let unknown = "无法确认登录状态，可在终端查看"
    static let usageTitle = "查看缓存用量"
    static let cacheWarning = "本环境缓存，账号和采集时间未核验"
    static let missingFields = "当前登录方式未提供邮箱或套餐"
    static let loading = "正在读取…"
    static let browserSession = "已在浏览器登录"
    static let loginTitle = "登录"
    static let startAndLoginTitle = "启动并登录"

    let body: Body
    var label: String { body == .browserSession ? "网页版 Claude" : "Claude Code 账号" }
    var missingIdentity = false
    var showsUsage = false
    /// The primary 登录 / 启动并登录 button, which also boots a stopped account.
    let login: Bool
    /// Button title when `login` is true (`启动并登录` while stopped, `登录` while running).
    var loginActionTitle: String? = nil
    /// Set only for `.browserSession`, from the guestd snapshot (#169).
    var browserEmail: String? = nil
    var browserPlan: String? = nil

    static func derive(status: ClaudeStatus?, vmState: AccountRuntime.VMState, mode: NetworkMode,
                       needsBinding: Bool, loadError: String?, awaitingGuest: Bool = false,
                       stopFailed: Bool = false) -> Self {
        if mode == .offline || needsBinding { return .init(body: .note(offlineHint), login: false) }
        let power = PowerControlSpec(vmState: vmState, awaitingGuest: awaitingGuest, stopFailed: stopFailed)
        if let progress = power.progressDetail { return .init(body: .note(progress), login: false) }
        switch vmState {
        case .stopped, .starting, .stopping: // only .stopped gets here
            return .init(body: .note(stopped), login: true, loginActionTitle: startAndLoginTitle)
        case .running:
            guard let status else { return .init(body: .note(loadError ?? loading), login: false) }
            guard let login = status.login else { return .init(body: .note(unknown), login: false) }
            if login {
                return .init(body: .account, missingIdentity: status.email == nil || status.plan == nil,
                             showsUsage: !status.usageCache.isEmpty, login: false)
            }
            if status.browserLoggedIn {
                return .init(body: .browserSession, login: false,
                             browserEmail: status.browserEmail, browserPlan: status.browserPlan)
            }
            return .init(body: .note(loggedOut), login: true, loginActionTitle: loginTitle)
        }
    }

    /// The card's main line, as the L2 matrix records it.
    var text: String {
        switch body {
        case .note(let text): return text
        case .account:
            var fields = [label]
            if missingIdentity { fields.append(Self.missingFields) }
            if showsUsage { fields.append(Self.usageTitle) }
            return fields.joined(separator: " · ")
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

extension AccountRuntime {
    func claudeCard(_ preview: ClaudeCard.Preview? = nil) -> ClaudeCardSpec {
        .derive(status: preview?.status ?? claude, vmState: preview?.vmState ?? vmState, mode: mode,
                needsBinding: NodeWizard.needsBinding(self), loadError: claudeStatusError,
                awaitingGuest: awaitingGuestStartup, stopFailed: stopWedged)
    }
}

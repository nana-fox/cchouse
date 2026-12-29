import CCHCore

/// 概览 account controls use the same lifecycle refusal as the operation entry points.
struct OverviewSpec: Equatable {
    struct FolderWarning {
        let sensitive: FolderPolicy.Warning?
        let connected: Bool

        init?(sensitive: FolderPolicy.Warning?, connected: Bool) {
            guard sensitive != nil || connected else { return nil }
            self.sensitive = sensitive
            self.connected = connected
        }

        var title: String { sensitive == nil ? "继续共享这个文件夹？" : "共享敏感目录？" }
        var confirm: String { sensitive == nil ? "继续共享" : "仍然添加" }
        var message: String {
            [sensitive?.message, connected ? AttachCwd.interruptWarning : nil]
                .compactMap { $0 }.joined(separator: "\n\n")
        }
    }

    enum Control: String, CaseIterable {
        case samePath = "沿用 Mac 路径"
        case addFolder = "添加文件夹"
        case removeFolder = "移除授权"
        /// 绑定节点 (offline, 本机网络, fixed node still unbound) or 更换出口网络 (bound fixed node) opens the node sheet.
        case network = "网络"
        case probe = "检测"
        case login = "登录"
        case copyPath = "复制路径"

        var writes: Bool { self != .copyPath }
    }

    let refusal: String?
    private let checking: Bool
    private let loginStartRefusal: String?

    static func derive(lifecycleRefusal: String?, checking: Bool, loginStartRefusal: String? = nil) -> Self {
        Self(refusal: lifecycleRefusal, checking: checking, loginStartRefusal: loginStartRefusal)
    }

    func isEnabled(_ control: Control) -> Bool { disabledReason(control) == nil }

    func disabledReason(_ control: Control) -> String? {
        guard control.writes else { return nil }
        if let refusal { return refusal }
        if control == .login, let loginStartRefusal { return loginStartRefusal }
        return control == .probe && checking ? "正在检测网络" : nil
    }
}

extension OverviewSpec {
    /// The 网络 card's button: 绑定网络 wherever a network is still missing (docs/ux/README.md §9),
    /// 更换出口网络 once one is bound. Only the unbound fixed-network account, which cannot start without it, makes it primary.
    struct NetworkAction: Equatable {
        let title: String
        let primary: Bool
    }

    static func networkAction(mode: NetworkMode, needsBinding: Bool) -> NetworkAction {
        switch mode {
        case .offline, .hostDirect: return .init(title: "绑定网络", primary: false)
        case .fixedNode: return needsBinding ? .init(title: "绑定网络", primary: true) : .init(title: "更换出口网络", primary: false)
        }
    }
}

extension OverviewSpec {
    enum GuestSpaceIssue { case space, files, afterUpgradeFailure, unreadable }

    static func spaceNote(guestFree: UInt64?, issue: GuestSpaceIssue?, macFree: UInt64?, macLow: Bool) -> String? {
        guard issue != nil || macLow || (guestFree != nil && macFree == nil) else { return nil }
        let unknown = "暂时无法获取"
        let guest = guestFree.map {
            if $0 == 0 { return "不足 0.1 GiB" }
            if $0 >= AccountDesktopApps.guestFreeReadingLimit { return "30 GiB 以上" }
            return HostDiskSpaceGuard.formatGiB($0)
        } ?? unknown
        let advice = switch (issue, macLow) {
        case (nil, true), (.unreadable, true): "请清理 Mac 上的文件。"
        case (_, true): "两边都要清理，请先清理 Mac。"
        case (.files, false): "环境内可用文件数不足，请在此环境的终端中清理不需要的小文件。"
        case (.space, false): "请在此环境的终端或浏览器中清理文件。"
        case (.afterUpgradeFailure, false): "启动此环境后，请在终端或浏览器中清理文件。"
        case (nil, false), (.unreadable, false): "稍后会自动再试。"
        }
        return "环境内还剩：\(guest)\nMac 还剩：\(macFree.map(HostDiskSpaceGuard.formatGiB) ?? unknown)\n\(advice)"
    }
}

extension OverviewSpec {
    static func systemUpdateNote(_ issue: AccountRuntime.SystemUpdateIssue, canGrant: Bool = false) -> String {
        switch issue {
        case .diskMismatch where canGrant:
            "系统组件未更新，磁盘与登记不符。如需授权 Claude Desktop，请点「打开」。"
        case .diskMismatch:
            "系统组件未更新，无法确认是原磁盘。请关机后导出备份，再恢复到新环境（备份仅含配置、Claude Code 和浏览器资料）。"
        case .unreadable:
            "系统组件未更新，无法核对应用登记。请检查数据目录权限。"
        case .pending:
            "系统组件未更新，桌面应用操作未完成。请等操作结束后重启环境。"
        case .modified:
            "系统组件未更新，系统文件检查未通过。请联系支持核对改动。"
        case .macSpace:
            "系统组件未更新，Mac 空间不足。请清理 Mac 上的文件后启动或重启环境。"
        case .guestSpace:
            "系统组件未更新，环境空间不足。请启动环境清理文件，再重启环境。"
        case .download:
            "系统组件未更新，下载失败。请检查网络后重启环境。"
        case .preparation:
            "系统组件未更新，安装包准备失败。请重启环境重试。"
        case .installation:
            "系统组件未更新，安装失败。请重启 cchouse 后重试。"
        }
    }

    static func browserUpdateNote(_ issue: AccountRuntime.BrowserUpdateIssue) -> String {
        switch issue {
        case .blocked: "浏览器未更新，环境未通过安装检查。请联系支持核对环境。"
        case .macSpace: "浏览器未更新，Mac 空间不足。请清理 Mac 上的文件后重启环境（同一更新的两次安装尝试至少间隔 24 小时）。"
        case .guestSpace: "浏览器未更新，环境空间不足。请清理环境内的文件，距上次安装尝试满 24 小时后再重启环境。"
        case .preparation: "浏览器未更新，安装准备失败。请重启环境重试。"
        case .installation: "浏览器未更新，安装失败。请在 24 小时后重启环境重试。"
        }
    }
}

extension AccountRuntime {
    func systemUpdateNote(remedy: DesktopAppRowSpec.Remedy?) -> String? {
        guard !restorePending, let issue = systemUpdateIssue, issue.target == systemUpgradeTarget else { return nil }
        // Use the registration already projected for the desktop row. A grant or completed
        // operation can remove a blocker before the next cold start.
        switch issue.reason {
        case .diskMismatch:
            guard desktopApps.presentation.diskMismatch, deferredDesktopGrant == nil else { return nil }
        case .pending:
            guard desktopApps.presentation.pending != nil else { return nil }
        default: break
        }
        return OverviewSpec.systemUpdateNote(issue.reason, canGrant: remedy == .grantDesktop)
    }

    var browserUpdateNote: String? {
        guard !restorePending, let issue = browserUpdateIssue,
              let manifest = upgradeManifest() ?? browserManifest(),
              AccountUpgrade(manifest: manifest, paths: paths, id: id).browserTarget == issue.pair.target
        else { return nil }
        return OverviewSpec.browserUpdateNote(issue.reason)
    }
}

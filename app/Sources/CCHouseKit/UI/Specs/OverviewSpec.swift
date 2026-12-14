import CCHCore

/// 概览 account controls use the same lifecycle refusal as the operation entry points.
struct OverviewSpec: Equatable {
    enum Control: String, CaseIterable {
        case samePath = "同路径"
        case addFolder = "添加"
        case removeFolder = "移除"
        case clipboardSync = "剪贴板同步"
        /// 绑定节点 (offline, 本机网络, fixed node still unbound) or 更换 (bound fixed node) opens the node sheet.
        case network = "网络"
        case probe = "检测"
        case login = "登录"
        case copyPath = "复制路径"

        var writes: Bool { self != .copyPath }
    }

    static let legacyClipboardMigrationReason = "请重启 cchouse 完成剪贴板设置迁移"

    let refusal: String?
    private let checking: Bool
    private let loginStartRefusal: String?
    let legacyClipboardDisabled: Bool

    static func derive(lifecycleRefusal: String?, checking: Bool, loginStartRefusal: String? = nil,
                       legacyClipboardDisabled: Bool = false) -> Self {
        Self(refusal: lifecycleRefusal, checking: checking, loginStartRefusal: loginStartRefusal,
             legacyClipboardDisabled: legacyClipboardDisabled)
    }

    func isEnabled(_ control: Control) -> Bool { disabledReason(control) == nil }

    func disabledReason(_ control: Control) -> String? {
        guard control.writes else { return nil }
        if let refusal { return refusal }
        if control == .clipboardSync, legacyClipboardDisabled { return Self.legacyClipboardMigrationReason }
        if control == .login, let loginStartRefusal { return loginStartRefusal }
        return control == .probe && checking ? "正在检测网络" : nil
    }
}

extension OverviewSpec {
    /// The 网络 card's button: 绑定网络 wherever a network is still missing (docs/ux/README.md §9),
    /// 更换 once one is bound. Only the unbound fixed-network account, which cannot start without it, makes it primary.
    struct NetworkAction: Encodable, Equatable {
        let title: String
        let primary: Bool
    }

    static func networkAction(mode: NetworkMode, needsBinding: Bool) -> NetworkAction {
        switch mode {
        case .offline, .hostDirect: return .init(title: "绑定网络", primary: false)
        case .fixedNode: return needsBinding ? .init(title: "绑定网络", primary: true) : .init(title: "更换", primary: false)
        }
    }
}

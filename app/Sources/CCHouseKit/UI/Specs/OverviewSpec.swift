/// 概览 account controls use the same lifecycle refusal as the operation entry points.
struct OverviewSpec: Equatable {
    enum Control: String, CaseIterable {
        case addFolder = "添加"
        case removeFolder = "移除"
        /// 配置 (offline), 绑定节点 (本机网络), 更换 (fixed node) open the node sheet.
        case network = "网络"
        case probe = "检测"
        case login = "登录"
        case copyPath = "复制路径"

        var writes: Bool { self != .copyPath }
    }

    let refusal: String?
    private let checking: Bool

    static func derive(lifecycleRefusal: String?, checking: Bool) -> Self {
        Self(refusal: lifecycleRefusal, checking: checking)
    }

    func isEnabled(_ control: Control) -> Bool { disabledReason(control) == nil }

    func disabledReason(_ control: Control) -> String? {
        guard control.writes else { return nil }
        if let refusal { return refusal }
        return control == .probe && checking ? "正在检测节点" : nil
    }
}

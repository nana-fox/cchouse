/// 概览: which controls may change the account right now. The only input is the account's lifecycle refusal
/// (AccountRuntime.lifecycleRefusal, the same state the backend refuses with): while it is set, every write
/// control is disabled and says why; read-only controls stay usable. The backend refusal stays as a second line.
struct OverviewSpec: Equatable {
    enum Control: String, CaseIterable {
        case addFolder = "添加"
        case removeFolder = "移除"
        /// 配置 (offline), 绑定节点 (本机网络), 更换 (fixed node) open the node sheet; 检测 can save a probe,
        /// pause the connection or schedule a reconnect.
        case network = "网络"
        case login = "登录"
        case copyPath = "复制路径"

        var writes: Bool { self != .copyPath }
    }

    /// Why the account refuses changes; nil when it is idle.
    let refusal: String?

    static func derive(lifecycleRefusal: String?) -> Self { Self(refusal: lifecycleRefusal) }

    func isEnabled(_ control: Control) -> Bool { !control.writes || refusal == nil }

    /// The help a disabled control shows instead of its own.
    func disabledReason(_ control: Control) -> String? { isEnabled(control) ? nil : refusal }
}

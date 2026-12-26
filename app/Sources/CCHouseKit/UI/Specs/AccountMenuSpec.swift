import CCHCore

/// 账号「…」菜单 (Issue #150 T3 / n): every applicable row is always listed. A row that cannot run right
/// now is disabled and says why, so the groups never change shape and separators cannot dangle.
struct MoreMenuSpec: Encodable, Equatable {
    static let managementActions: [Action] = [.rename, .exportBackup, .copyCommand, .setDefault, .reset, .delete]

    enum Action: String, Encodable {
        case copyCommand, setDefault, rename, restart, exportBackup, extensions, preferences, reset, delete

        var title: String {
            switch self {
            case .copyCommand: "复制终端命令"
            case .setDefault: "设为命令行默认环境"
            case .rename: "重命名…"
            case .restart: "重启环境"
            case .exportBackup: "导出备份…"
            case .extensions: ExtensionsEntrySpec.title
            case .preferences: "设置…"
            case .reset: "重置环境…"
            case .delete: "删除环境…"
            }
        }
    }

    static let mainMenuActions: [Action] = [.restart, .rename, .exportBackup, .reset, .delete]

    struct Item: Encodable, Equatable {
        let action: Action
        let title: String
        var disabledReason: String? = nil
        var danger = false
        var isEnabled: Bool { disabledReason == nil }
        var menuTitle: String { title.hasSuffix("…") ? String(title.dropLast()) : title }
    }

    enum Entry: Equatable {
        case status(String)
        case item(Item)
        case separator
    }

    let entries: [Entry]

    var items: [Item] { entries.compactMap { if case .item(let item) = $0 { return item }; return nil } }

    func item(for action: Action) -> Item? {
        items.first { $0.action == action }
    }

    static func derive(power: PowerControlSpec, operationStatus: String? = nil,
                       cliInstalled: Bool, showsDefaultControls: Bool, isDefault: Bool,
                       baseAvailable: Bool = true, baseWorking: Bool = false) -> Self {
        let lifecycleRefusal = power.lifecycleRefusal
        let exportReason = lifecycleRefusal ?? (power.vmState == .stopping ? "正在关机…" : nil)
        let resetReason = lifecycleRefusal ?? (!baseAvailable ? "准备未完成" : (baseWorking ? "正在准备…" : nil))

        var account: [Item] = []
        if cliInstalled { account.append(Item(action: .copyCommand, title: Action.copyCommand.title)) }
        if showsDefaultControls, !isDefault { account.append(Item(action: .setDefault, title: Action.setDefault.title)) }
        account.append(Item(action: .rename, title: Action.rename.title, disabledReason: power.renameRefusal))
        account.append(Item(action: .restart, title: Action.restart.title, disabledReason: power.restartRefusal))
        account.append(Item(action: .exportBackup, title: Action.exportBackup.title, disabledReason: exportReason))
        let global = [Action.extensions, .preferences].map { Item(action: $0, title: $0.title) }
        let destructive = [Item(action: .reset, title: Action.reset.title, disabledReason: resetReason),
                           Item(action: .delete, title: Action.delete.title, disabledReason: lifecycleRefusal, danger: true)]

        let status = power.stopFailed ? lifecycleRefusal : operationStatus ?? lifecycleRefusal
        var entries: [Entry] = status.map { [.status($0)] } ?? []
        entries += join([account, global, destructive])
        return Self(entries: entries)
    }

    /// Non-empty groups with exactly one separator between neighbours: never first, last or doubled.
    static func join(_ groups: [[Item]]) -> [Entry] {
        groups.filter { !$0.isEmpty }.enumerated().flatMap { index, group in
            (index == 0 ? [] : [Entry.separator]) + group.map(Entry.item)
        }
    }

    /// The structural rule the matrix asserts for every state.
    var separatorsAreWellFormed: Bool {
        let kinds = entries.filter { if case .status = $0 { return false }; return true }
        guard let first = kinds.first, let last = kinds.last else { return true }
        if first == .separator || last == .separator { return false }
        return !zip(kinds, kinds.dropFirst()).contains { $0 == .separator && $1 == .separator }
    }
}

extension AppModel {
    func moreMenuSpec(for rt: AccountRuntime, cliInstalled override: Bool? = nil) -> MoreMenuSpec {
        let cliInstalled = override ?? self.cliInstalled
        return .derive(power: rt.powerControl,
                       operationStatus: rt.operationStatus, cliInstalled: cliInstalled,
                       showsDefaultControls: Self.showsDefaultControls(accounts: runtimes.count, cliInstalled: cliInstalled),
                       isDefault: isDefault(rt), baseAvailable: baseAvailable, baseWorking: baseBlocksAccountActions)
    }

    func performMoreMenuAction(_ action: MoreMenuSpec.Action, for rt: AccountRuntime) {
        switch action {
        case .copyCommand:
            let command = rt.id.cliAttachCommand
            if CCCopyLink.copyText(command) {
                showToast("已复制 \(command.count > 28 ? String(command.prefix(28)) + "…" : command)")
            }
        case .setDefault: setDefault(rt)
        case .rename: presentRenameSheet(for: rt)
        case .restart: restart(rt)
        case .exportBackup: sheet = .exportBackup(rt)
        case .reset: dialog = .reset(rt)
        case .extensions: presentGlobalSheet(.extensions)
        case .preferences: presentGlobalSheet(.preferences)
        case .delete: dialog = .delete(rt)
        }
    }
}

extension MoreMenuSpec.Entry: Encodable {
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .status(let text): try c.encode(["status": text])
        case .separator: try c.encode("—")
        case .item(let item): try c.encode(item)
        }
    }
}

/// Power changes have stricter admission than browsing or using an existing terminal.
struct PowerControlSpec {
    let vmState: AccountRuntime.VMState
    var lifecycleRefusal: String?
    var editingPlugin = false
    var needsBinding = false
    var preparing = false
    /// The VM runs, but the guest has not answered yet.
    var awaitingGuest = false
    /// The stop timed out: `lifecycleRefusal` says what to do, nothing is in progress any more.
    var stopFailed = false
    var canCancelBrowser = false
    var switchBusy: Bool { transition != nil && !canCancelBrowser }

    static let stopFailedRefusal = "环境未能停止，请重启 cchouse"
    static func title(_ vmState: AccountRuntime.VMState) -> String { vmState == .stopped ? "启动" : "关机" }
    var isOn: Bool { vmState != .stopped }
    var accessibilityValue: String {
        progress ?? (isOn ? "已开机" : "已关机")
    }
    /// The unsettled power state shared by the switch, the environment name and the overview.
    var progress: String? { transition ?? (vmState == .stopping ? "关机未完成" : nil) }
    /// `progress`, plus what to do about a stop that timed out.
    var progressDetail: String? { transition ?? progress.map { $0 + "，请重启 cchouse" } }

    /// Powering on or off. Only optional browser maintenance accepts switch clicks in transition.
    var transition: String? {
        switch vmState {
        case .starting: "正在启动…"
        case .stopping: stopFailed ? nil : "正在关机…"
        case .running: awaitingGuest ? "正在启动…" : nil
        case .stopped: nil
        }
    }

    private var conflict: String? {
        lifecycleRefusal ?? (editingPlugin ? AccountTxn.Kind.configurePlugin.status : nil)
    }

    var renameRefusal: String? { conflict }

    var startRefusal: String? {
        if let conflict { return conflict }
        if preparing { return "正在准备，请稍候" }
        return needsBinding ? "需先绑定网络" : nil
    }

    var shutdownRefusal: String? {
        if canCancelBrowser { return nil }
        if let conflict { return conflict }
        switch vmState {
        case .stopped: return "已关机"
        case .stopping: return "正在关机…"
        case .starting, .running: return nil
        }
    }

    var toggleRefusal: String? { isOn ? shutdownRefusal : startRefusal }

    func refusal(for action: AppModel.ActiveTerminalAction) -> String? {
        action == .shutdown ? shutdownRefusal : restartRefusal
    }

    var restartRefusal: String? {
        if let conflict { return conflict }
        switch vmState {
        case .stopped: return needsBinding ? "需先绑定网络" : "已关机"
        case .starting: return "正在启动…"
        case .stopping: return "正在关机…"
        case .running: return startRefusal
        }
    }
}

extension AccountRuntime {
    var powerControl: PowerControlSpec {
        .init(vmState: vmState, lifecycleRefusal: lifecycleRefusal, editingPlugin: pluginBeingEdited != nil,
              needsBinding: NodeWizard.needsBinding(self), preparing: preparationBlocksStart(),
              awaitingGuest: awaitingGuestStartup, stopFailed: stopWedged, canCancelBrowser: canCancelBrowser)
    }
}

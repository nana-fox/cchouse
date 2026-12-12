import CCHCore
import CoreGraphics

/// 账号「…」菜单 (Issue #150 T3 / n): every applicable row is always listed. A row that cannot run right
/// now is disabled and says why, so the groups never change shape and separators cannot dangle.
struct MoreMenuSpec: Encodable, Equatable {
    /// Fixed: the menu never jumps wider when 复制命令 appears.
    static let width: CGFloat = 248

    enum Action: String, Encodable {
        case copyCommand, setDefault, restart, changeTier, exportBackup, extensions, preferences, reset, delete

        func title(targetTier: SizeTier = .standard) -> String {
            switch self {
            case .copyCommand: "复制命令"
            case .setDefault: "设为默认"
            case .restart: "重启账号"
            case .changeTier: "改为\(targetTier.label)账号…"
            case .exportBackup: "导出备份…"
            case .extensions: ExtensionsEntrySpec.title
            case .preferences: "偏好设置…"
            case .reset: "重置账号…"
            case .delete: "删除账号…"
            }
        }
    }

    static let mainMenuActions: [Action] = [.restart, .exportBackup, .reset, .delete]

    struct Item: Encodable, Equatable {
        let action: Action
        let title: String
        var disabledReason: String? = nil
        var danger = false
        var isEnabled: Bool { disabledReason == nil }
    }

    enum Entry: Equatable {
        case status(String)
        case item(Item)
        case separator
    }

    let entries: [Entry]

    var items: [Item] { entries.compactMap { if case .item(let item) = $0 { return item }; return nil } }

    static func derive(power: PowerControlSpec, operationStatus: String? = nil,
                       cliInstalled: Bool, showsDefaultControls: Bool, isDefault: Bool,
                       baseAvailable: Bool = true, baseWorking: Bool = false, targetTier: SizeTier = .standard) -> Self {
        let lifecycleRefusal = power.lifecycleRefusal
        let exportReason = lifecycleRefusal ?? (power.vmState == .stopping ? "正在关机…" : nil)
        let resetReason = lifecycleRefusal ?? (!baseAvailable ? "运行环境未就绪" : (baseWorking ? "运行环境准备中" : nil))

        var account: [Item] = []
        if cliInstalled { account.append(Item(action: .copyCommand, title: Action.copyCommand.title())) }
        if showsDefaultControls, !isDefault { account.append(Item(action: .setDefault, title: Action.setDefault.title())) }
        account.append(Item(action: .restart, title: Action.restart.title(), disabledReason: power.restartRefusal))
        account.append(Item(action: .changeTier, title: Action.changeTier.title(targetTier: targetTier), disabledReason: power.tierRefusal))
        account.append(Item(action: .exportBackup, title: Action.exportBackup.title(), disabledReason: exportReason))
        let global = [Action.extensions, .preferences].map { Item(action: $0, title: $0.title()) }
        let destructive = [Item(action: .reset, title: Action.reset.title(), disabledReason: resetReason),
                           Item(action: .delete, title: Action.delete.title(), disabledReason: lifecycleRefusal, danger: true)]

        var entries: [Entry] = (operationStatus ?? lifecycleRefusal).map { [.status($0)] } ?? []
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
                       operationStatus: rt.operation?.kind.status, cliInstalled: cliInstalled,
                       showsDefaultControls: Self.showsDefaultControls(accounts: runtimes.count, cliInstalled: cliInstalled),
                       isDefault: isDefault(rt), baseAvailable: baseAvailable, baseWorking: baseSetup.isWorking,
                       targetTier: rt.alternateTier)
    }

    func performMoreMenuAction(_ action: MoreMenuSpec.Action, for rt: AccountRuntime) {
        switch action {
        case .copyCommand:
            let command = rt.id.cliAttachCommand
            if CCCopyLink.copyText(command) {
                showToast("已复制 \(command.count > 28 ? String(command.prefix(28)) + "…" : command)")
            }
        case .setDefault: setDefault(rt)
        case .restart: restart(rt)
        case .changeTier: requestTierChange(rt, to: rt.alternateTier)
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

    static func title(_ vmState: AccountRuntime.VMState) -> String { vmState == .stopped ? "启动" : "关机" }
    var isOn: Bool { vmState != .stopped }
    var accessibilityValue: String {
        switch vmState {
        case .starting: "正在启动…"
        case .stopping: "正在关机…"
        case .running: "已开机"
        case .stopped: "已关机"
        }
    }

    private var conflict: String? {
        lifecycleRefusal ?? (editingPlugin ? AccountTxn.Kind.configurePlugin.status : nil)
    }

    var startRefusal: String? {
        if let conflict { return conflict }
        if preparing { return "正在准备运行环境，请等待完成" }
        return needsBinding ? "需先绑定网络" : nil
    }

    var shutdownRefusal: String? {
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

    var tierRefusal: String? {
        conflict ?? (vmState == .stopped ? nil : "关机后可更改")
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
    var alternateTier: SizeTier {
        config.memoryMiB < SizeTier.standard.memoryMiB ? .standard : .light
    }

    var powerControl: PowerControlSpec {
        .init(vmState: vmState, lifecycleRefusal: lifecycleRefusal, editingPlugin: pluginBeingEdited != nil,
              needsBinding: NodeWizard.needsBinding(self), preparing: preparationBlocksStart())
    }
}

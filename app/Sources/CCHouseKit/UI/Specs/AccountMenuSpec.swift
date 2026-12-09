import CoreGraphics

/// 账号「…」菜单 (Issue #150 T3 / n): every applicable row is always listed. A row that cannot run right
/// now is disabled and says why, so the groups never change shape and separators cannot dangle.
struct MoreMenuSpec: Encodable, Equatable {
    /// Fixed: the menu never jumps wider when 复制命令 appears.
    static let width: CGFloat = 248

    enum Action: String, Encodable { case copyCommand, setDefault, restart, exportBackup, reset, extensions, delete }

    struct Item: Encodable, Equatable {
        let action: Action
        let title: String
        var code: String? = nil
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

    static func derive(vmState: AccountRuntime.VMState, lifecycleRefusal: String?, operationStatus: String? = nil,
                       cliInstalled: Bool, attachCommand: String, showsDefaultControls: Bool, isDefault: Bool,
                       baseAvailable: Bool = true, baseWorking: Bool = false) -> Self {
        let restartReason: String? = lifecycleRefusal ?? {
            switch vmState {
            case .running: return nil
            case .stopped: return "已关机"
            case .starting: return "正在启动…"
            case .stopping: return "正在关机…"
            }
        }()
        let exportReason = lifecycleRefusal ?? (vmState == .stopping ? "正在关机…" : nil)
        let resetReason = lifecycleRefusal ?? (!baseAvailable ? "运行环境未就绪" : (baseWorking ? "运行环境准备中" : nil))

        var groups: [[Item]] = []
        groups.append(cliInstalled ? [Item(action: .copyCommand, title: "复制命令", code: attachCommand)] : [])
        var account: [Item] = []
        if showsDefaultControls, !isDefault { account.append(Item(action: .setDefault, title: "设为默认", code: "cch claude")) }
        account.append(Item(action: .restart, title: "重启", disabledReason: restartReason))
        account.append(Item(action: .exportBackup, title: "导出备份…", disabledReason: exportReason))
        account.append(Item(action: .reset, title: "重置…", disabledReason: resetReason))
        groups.append(account)
        // The global 扩展 sheet, its own group just above the red 删除… (docs/ux/README.md §11.1).
        groups.append([Item(action: .extensions, title: ExtensionsEntrySpec.title)])
        groups.append([Item(action: .delete, title: "删除…", disabledReason: lifecycleRefusal, danger: true)])

        var entries: [Entry] = (operationStatus ?? lifecycleRefusal).map { [.status($0)] } ?? []
        entries += join(groups)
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

/// 启动 / 关机 from the sidebar's context menu and the toolbar switch: one gate, one reason.
enum PowerControlSpec {
    static func title(_ vmState: AccountRuntime.VMState) -> String { vmState == .stopped ? "启动" : "关机" }

    static func disabledReason(vmState: AccountRuntime.VMState, lifecycleRefusal: String?) -> String? {
        lifecycleRefusal ?? (vmState == .stopping ? "正在关机…" : nil)
    }
}

import CCHCore
import Foundation

struct NodeSheetSnapshot {
    let flavor: NodeWizard.Flavor
    let netMode: NetworkMode
    let phase: NodeWizard.Phase
    var willRestart = false
    var duplicateName: String? = nil
    var hasExitText = false
    var latencyMs: Int? = nil
}

struct NodeSheetSpec: Equatable, Encodable {
    struct ModeOption: Equatable, Encodable {
        let mode: NetworkMode
        let title: String
    }

    static let defaultNetMode: NetworkMode = .fixedNode
    static let highLatencyThresholdMs = 2500
    static let modeOptions: [ModeOption] = [
        .init(mode: .fixedNode, title: "独立代理"),
        .init(mode: .hostDirect, title: "本机网络"),
        .init(mode: .offline, title: "离线"),
    ]
    static var modeOrder: [NetworkMode] { modeOptions.map(\.mode) }

    static func modeDescription(for mode: NetworkMode) -> String {
        switch mode {
        case .fixedNode: return "只通过你的代理上网，代理断开就暂停联网。"
        case .hostDirect: return "直接用这台 Mac 的网络，多个账号共用同一 IP。"
        case .offline: return "不联网，之后可随时绑定代理。"
        }
    }

    static let cloudNodesURL = URL(string: "https://cchouse.app/cloud")!

    let title: String
    let showModePicker: Bool
    var modeDescription: String? = nil
    let warning: String?
    let readyPrimaryTitle: String?
    let readySecondaryTitle: String?
    var applyTitle: String? = nil
    var checkTitle: String? = nil
    var secondaryTitle: String? = nil
    var duplicateNote: String? = nil
    var getNodeLinkTitle: String? = nil
    var latencyNote: String? = nil

    static func duplicateNote(_ name: String) -> String { "与「\(name)」IP 相同" }

    static func derive(_ snapshot: NodeSheetSnapshot) -> Self {
        let title: String
        let warning: String?
        switch snapshot.flavor {
        case .new:
            title = "新建账号"
            warning = nil
        case .replace:
            title = "更换代理"
            warning = "切换地区后，可能需要重新验证登录"
        case .upgrade:
            title = "绑定代理"
            warning = "绑定后只通过代理上网：代理断开就暂停联网，也不能再改回本机网络。"
        case .configure:
            title = "绑定代理"
            warning = "绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。"
        }

        let duplicate = snapshot.duplicateName.map(duplicateNote)
        switch snapshot.phase {
        case .edit:
            let checksNode = snapshot.flavor != .new || snapshot.netMode == .fixedNode
            let showPicker = snapshot.flavor == .new
            return Self(title: title, showModePicker: showPicker,
                        modeDescription: showPicker ? modeDescription(for: snapshot.netMode) : nil,
                        warning: warning, readyPrimaryTitle: nil, readySecondaryTitle: nil,
                        checkTitle: checksNode ? (duplicate == nil ? "检测" : "仍然检测") : nil,
                        duplicateNote: checksNode ? duplicate : nil,
                        getNodeLinkTitle: checksNode && !snapshot.hasExitText ? "了解独享代理" : nil)
        case .ready:
            return Self(title: title, showModePicker: false, warning: nil,
                        readyPrimaryTitle: snapshot.netMode == .offline ? "完成" : "登录 Claude",
                        readySecondaryTitle: "添加文件夹…")
        case .passed:
            let bindsExisting = snapshot.flavor == .upgrade || snapshot.flavor == .configure
            let action: String
            if bindsExisting {
                action = snapshot.willRestart ? "重启并绑定" : "绑定"
            } else {
                action = snapshot.flavor == .new ? "创建" : "更换"
            }
            let latencyNote: String?
            if let ms = snapshot.latencyMs, ms >= highLatencyThresholdMs {
                latencyNote = "延迟较高（\(ms)ms），运行中易触发断线保护；经中转连接时建议换用更近的中转代理。"
            } else {
                latencyNote = nil
            }
            return Self(title: title, showModePicker: false, warning: bindsExisting ? warning : nil,
                        readyPrimaryTitle: nil, readySecondaryTitle: nil, applyTitle: action,
                        secondaryTitle: "返回", duplicateNote: duplicate, latencyNote: latencyNote)
        case .checking:
            return Self(title: title, showModePicker: false, warning: nil,
                        readyPrimaryTitle: nil, readySecondaryTitle: nil, secondaryTitle: "取消")
        case .failed, .building, .createdIncomplete:
            return Self(title: title, showModePicker: false, warning: nil,
                        readyPrimaryTitle: nil, readySecondaryTitle: nil)
        }
    }
}

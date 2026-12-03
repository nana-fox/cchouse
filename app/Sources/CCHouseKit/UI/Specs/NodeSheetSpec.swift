import CCHCore

struct NodeSheetSnapshot {
    let flavor: NodeWizard.Flavor
    let netMode: NetworkMode
    let phase: NodeWizard.Phase
    var willRestart = false
}

struct NodeSheetSpec: Equatable, Encodable {
    struct ModeOption: Equatable, Encodable {
        let mode: NetworkMode
        let title: String
    }

    static let defaultNetMode: NetworkMode = .fixedNode
    static let modeOptions: [ModeOption] = [
        .init(mode: .fixedNode, title: "固定节点"),
        .init(mode: .hostDirect, title: "本机网络"),
        .init(mode: .offline, title: "离线"),
    ]
    static var modeOrder: [NetworkMode] { modeOptions.map(\.mode) }

    let title: String
    let showModePicker: Bool
    let warning: String?
    let readyPrimaryTitle: String?
    let readySecondaryTitle: String?
    var applyTitle: String? = nil

    static func derive(_ snapshot: NodeSheetSnapshot) -> Self {
        let title: String
        let warning: String?
        switch snapshot.flavor {
        case .new:
            title = "新建账号"
            warning = nil
        case .replace:
            title = "更换节点"
            warning = "更换地区可能触发风控"
        case .upgrade:
            title = "绑定固定节点"
            warning = "绑定后单向锁定，无法切回本机网络。"
        case .configure:
            title = "绑定固定节点"
            warning = "绑定后单向锁定，无法切回离线或本机网络。"
        }

        switch snapshot.phase {
        case .edit:
            return Self(title: title, showModePicker: snapshot.flavor == .new, warning: warning,
                        readyPrimaryTitle: nil, readySecondaryTitle: nil)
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
                action = snapshot.flavor == .new ? "创建" : "应用"
            }
            return Self(title: title, showModePicker: false, warning: bindsExisting ? warning : nil,
                        readyPrimaryTitle: nil, readySecondaryTitle: nil, applyTitle: action)
        case .checking, .failed, .building:
            return Self(title: title, showModePicker: false, warning: nil,
                        readyPrimaryTitle: nil, readySecondaryTitle: nil)
        }
    }
}

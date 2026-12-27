import CCHCore
import Foundation

enum NodeReplacePath: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case replaceExit = "replace_exit"
    case swapRelay = "swap_relay"

    var title: String {
        switch self {
        case .replaceExit: return "更换出口网络"
        case .swapRelay: return "仅更换前置中转"
        }
    }
}

struct NodeSheetSnapshot {
    let flavor: NodeWizard.Flavor
    let netMode: NetworkMode
    let phase: NodeWizard.Phase
    var willRestart = false
    var duplicateName: String? = nil
    var hasExitText = false
    var latencyMs: Int? = nil
    var exitRisks: [ExitRiskAdvisory] = []
    var replacePath: NodeReplacePath = .replaceExit
    var canSwapRelay = false
    var previousExitIP: String? = nil
    var probedExitIP: String? = nil
}

struct NodeSheetSpec: Equatable, Encodable {
    struct ModeOption: Equatable, Encodable {
        let mode: NetworkMode
        let title: String
    }

    struct ExitIPVerification: Equatable, Encodable {
        enum Tone: String, Equatable, Encodable {
            case unchanged
            case drifted
            case unverified
        }

        let tone: Tone
        let message: String
    }

    static let defaultNetMode: NetworkMode = .fixedNode
    static let highLatencyThresholdMs = 2500
    static let modeOptions: [ModeOption] = [
        .init(mode: .fixedNode, title: "独立网络"),
        .init(mode: .hostDirect, title: "本机网络"),
        .init(mode: .offline, title: "离线"),
    ]
    static var modeOrder: [NetworkMode] { modeOptions.map(\.mode) }

    static func modeDescription(for mode: NetworkMode) -> String {
        switch mode {
        case .fixedNode: return "仅通过此网络上网，断开时暂停联网。"
        case .hostDirect: return "仅隔离文件与环境，无断网保护，直接共用 Mac 出口 IP。"
        case .offline: return "不联网，稍后可随时绑定网络。"
        }
    }

    static let networkGuideURL = URL(string: "https://cchouse.app/docs/network")!

    let title: String
    let showModePicker: Bool
    var showReplacePathPicker: Bool? = nil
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
    var exitRisks: [ExitRiskAdvisory]? = nil
    var exitIPVerification: ExitIPVerification? = nil

    static func duplicateNote(_ name: String) -> String { "与「\(name)」IP 相同" }

    static func derive(_ snapshot: NodeSheetSnapshot) -> Self {
        let isSwapRelay = snapshot.flavor == .replace && snapshot.canSwapRelay && snapshot.replacePath == .swapRelay
        let title: String
        let warning: String?
        switch snapshot.flavor {
        case .new:
            title = "新建环境"
            warning = nil
        case .replace:
            title = "更换网络"
            warning = isSwapRelay ? nil : "切换地区后，可能需要重新验证登录"
        case .upgrade:
            title = "绑定独立网络"
            warning = "以后仅经此网络上网，无法改回本机网络。"
        case .configure:
            title = "绑定独立网络"
            warning = "以后仅经此网络上网，无法改回离线或本机网络。"
        }

        let duplicate = snapshot.duplicateName.map(duplicateNote)
        switch snapshot.phase {
        case .edit:
            let checksNode = snapshot.flavor != .new || snapshot.netMode == .fixedNode
            let showPicker = snapshot.flavor == .new
            let showReplacePicker: Bool? = (snapshot.flavor == .replace && snapshot.canSwapRelay) ? true : nil
            let editWarning = snapshot.flavor == .replace ? warning : nil
            let editDuplicate = isSwapRelay ? nil : (checksNode ? duplicate : nil)
            let showGetNodeLink = checksNode && !isSwapRelay && !snapshot.hasExitText
            return Self(title: title, showModePicker: showPicker,
                        showReplacePathPicker: showReplacePicker,
                        modeDescription: showPicker ? modeDescription(for: snapshot.netMode) : nil,
                        warning: editWarning, readyPrimaryTitle: nil, readySecondaryTitle: nil,
                        checkTitle: checksNode ? (editDuplicate == nil ? "检测" : "仍然检测") : nil,
                        duplicateNote: editDuplicate,
                        getNodeLinkTitle: showGetNodeLink ? "了解独立网络" : nil)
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
                latencyNote = "延迟较高（\(ms)ms），使用中可能容易断线。"
            } else {
                latencyNote = nil
            }
            let verification: ExitIPVerification?
            if isSwapRelay,
               let probed = snapshot.probedExitIP?.trimmingCharacters(in: .whitespacesAndNewlines), !probed.isEmpty {
                if let prev = snapshot.previousExitIP?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
                    if probed == prev {
                        verification = .init(
                            tone: .unchanged,
                            message: "出口 IP 未变化（\(probed)），切换中转不会改变出口地区。"
                        )
                    } else {
                        verification = .init(
                            tone: .drifted,
                            message: "注意：新链路探测到的出口 IP（\(probed)）与原出口（\(prev)）不一致，可能触发风控或重新验证。"
                        )
                    }
                } else {
                    verification = .init(
                        tone: .unverified,
                        message: "未记录原出口 IP，本次探测出口为 \(probed)，无法比对是否变化。"
                    )
                }
            } else {
                verification = nil
            }
            return Self(title: title, showModePicker: false, warning: bindsExisting ? warning : nil,
                        readyPrimaryTitle: nil, readySecondaryTitle: nil, applyTitle: action,
                        secondaryTitle: "返回", duplicateNote: duplicate, latencyNote: latencyNote,
                        exitRisks: snapshot.exitRisks.isEmpty ? nil : snapshot.exitRisks,
                        exitIPVerification: verification)
        case .checking:
            return Self(title: title, showModePicker: false, warning: nil,
                        readyPrimaryTitle: nil, readySecondaryTitle: nil, secondaryTitle: "取消")
        case .failed, .building, .createdIncomplete:
            return Self(title: title, showModePicker: false, warning: nil,
                        readyPrimaryTitle: nil, readySecondaryTitle: nil)
        }
    }
}

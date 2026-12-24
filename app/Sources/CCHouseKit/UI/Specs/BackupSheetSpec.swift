import CCHCore

enum AccountEntryMode {
    case new, restore
}

struct AccountEntrySpec: Encodable {
    let title: String
    let restoreLink: String?
    let backLabel: String?

    static func derive(mode: AccountEntryMode, nodePhase: NodeWizard.Phase, restore: RestoreSheetSpec) -> Self {
        switch mode {
        case .new:
            return .init(title: "新建环境", restoreLink: nodePhase == .edit ? "恢复备份" : nil, backLabel: nil)
        case .restore:
            return .init(title: "恢复环境", restoreLink: nil, backLabel: restore.canGoToNew ? "返回新建环境" : nil)
        }
    }
}

struct RestoreSheetSpec: Encodable {
    static let failedNodeNote = "备份中的网络不可用，恢复后需重新绑定。"
    static let downloadingNote = "密码正确。中途断开也能接着下载。"
    static let pendingNodeNote = "绑定独立网络后即可启动。"
    let primaryTitle: String?
    var secondaryTitle: String? = nil
    var hasCancel = false
    var isWorking = false
    var canGoToNew = false
    var browserNote: String? = nil
    var pendingNote: String? = nil

    static func derive(phase: RestoreFlow.Phase, pendingNode: Bool = false) -> Self {
        switch phase {
        case .pickFile: return .init(primaryTitle: "继续", hasCancel: true, canGoToNew: true)
        case .verifyingLink, .downloading, .inspecting, .restoring:
            return .init(primaryTitle: nil, hasCancel: true, isWorking: true)
        case .downloadInterrupted:
            return .init(primaryTitle: "继续下载", hasCancel: true)
        case .preview: return .init(primaryTitle: "恢复", secondaryTitle: "返回", hasCancel: true)
        case .failed: return .init(primaryTitle: nil, secondaryTitle: "返回", hasCancel: true, canGoToNew: true)
        case .createdIncomplete: return .init(primaryTitle: "前往环境")
        case .ready(_, let restoredBrowser):
            return .init(primaryTitle: pendingNode ? "绑定网络" : "打开", secondaryTitle: pendingNode ? nil : "完成",
                         browserNote: !pendingNode && restoredBrowser ? "Google 等站点可能需要重新登录。" : nil,
                         pendingNote: pendingNode ? pendingNodeNote : nil)
        }
    }
}

/// Settings or bookmarks alone can produce an archive. Its presence says nothing about sign-in.
struct RestoreContentsSpec: Encodable {
    let claudeLabel: String
    let browserLabel: String
    let restoreBrowserState: Bool

    init(_ backup: AccountBackupCoordinator.InspectedBackup, skipBrowser: Bool) {
        claudeLabel = backup.claudeArchiveURL == nil ? "Claude Code 资料 · 未包含" : "Claude Code 资料 · 已包含"
        restoreBrowserState = backup.browserArchiveURL != nil && !skipBrowser
        if backup.browserArchiveURL == nil {
            browserLabel = "浏览器资料 · 未包含"
        } else {
            browserLabel = restoreBrowserState ? "浏览器资料 · 已包含" : "浏览器资料 · 已包含，本次跳过"
        }
    }
}

struct ExportSheetSpec: Encodable {
    /// Combined standing note on the export form (docs/ux/README.md §8).
    private static let scope = "、已有的 Claude Code 和浏览器资料，不包含桌面应用的资料和登录状态、服务扩展数据或其他工作文件，恢复后可能需要重新登录。"
    static let standardNote = "备份保留环境配置" + scope
    static let nodeSecretNote = "备份保留环境配置（含加密的网络凭据）" + scope
    static let uploadingNote = "上传的是加密后的文件，没有密码无法打开。"
    static let savePasswordNote = "关闭后将无法再查看密码，请先保存。"
    static let previousLinkTitle = "上次的备份链接"
    static let previousLinkRevoke = "撤销上次链接"
    static let previousLinkConfirmation = "撤销后，上次的链接不能再用来恢复备份。"
    static let previousLinkConfirm = "确认撤销"
    static let previousLinkKeep = "保留"
    let primaryTitle: String?
    var extraTitle: String? = nil
    var secondaryTitle: String? = nil
    var hasCancel = false
    var isWorking = false
    var refusal: String? = nil
    var nodeNote: String? = nil
    var passwordNote: String? = nil
    var sessionWarning: String? = nil

    // A connection can arrive while the save panel covers the original form.
    func needsSessionWarning(externalSessions: Int) -> Bool {
        externalSessions > 0 && sessionWarning == nil
    }

    /// Only a bound fixed node has connection details to export; pending binding, host-direct and offline do not.
    static func includesNodeSecret(mode: NetworkMode, needsBinding: Bool) -> Bool {
        mode == .fixedNode && !needsBinding
    }

    static func summaryNote(mode: NetworkMode, needsBinding: Bool) -> String {
        includesNodeSecret(mode: mode, needsBinding: needsBinding) ? nodeSecretNote : standardNote
    }

    static func derive(phase: ExportBackupSheet.Phase, mode: NetworkMode, needsBinding: Bool,
                       lifecycleRefusal: String?, stopping: Bool, externalSessions: Int = 0) -> Self {
        switch phase {
        case .form:
            // Main action remains "保存到本机…" so pressing Return never uploads.
            return .init(primaryTitle: "保存到本机…", extraTitle: "生成备份链接", hasCancel: true,
                         refusal: lifecycleRefusal ?? (stopping ? "环境正在关机，请稍候。" : nil),
                         nodeNote: includesNodeSecret(mode: mode, needsBinding: needsBinding) ? nodeSecretNote : nil,
                         sessionWarning: externalSessions > 0
                             ? "导出会断开此环境的外部终端和 SSH 连接，正在运行的命令可能中断。请先保存工作。" : nil)
        case .working: return .init(primaryTitle: nil, hasCancel: true, isWorking: true)
        case .failed: return .init(primaryTitle: nil, secondaryTitle: "返回", hasCancel: true)
        case .done(_, let password):
            return .init(primaryTitle: "完成", extraTitle: password == nil ? nil : "复制密码",
                         secondaryTitle: "在访达中显示", passwordNote: password == nil ? nil : savePasswordNote)
        case .linkCreated(_, _, _, let isRevoked):
            return .init(primaryTitle: "完成", secondaryTitle: isRevoked ? nil : "撤销链接")
        }
    }
}

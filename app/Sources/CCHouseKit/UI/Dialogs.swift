import CCHCore
import SwiftUI

enum AccountErrorPresentation {
    static func message(_ error: Error) -> String {
        switch error as? AccountStore.StoreError {
        case .idMismatch(let directory, let account):
            return "环境目录「\(directory)」与其中的环境「\(account)」不匹配。请在访达中核对原件。"
        case .lockViolation(let id, _):
            return "环境「\(id)」已锁定为独立网络，当前网络配置不一致。请恢复原有的网络配置。"
        case .illegalTransition(let from, let to):
            let names = Dictionary(uniqueKeysWithValues: NodeSheetSpec.modeOptions.map { ($0.mode, $0.title) })
            return "无法从「\(names[from] ?? "")」切换到「\(names[to] ?? "")」。"
        case .bindingRequired:
            return "请先绑定网络，再切换网络模式。"
        case .missingNode:
            return "请为独立网络环境填写网络地址。"
        default:
            return UserErrorFormatter.message(error)
        }
    }
}

/// Native alerts for 关机 / 重置 / 删除 / 允许访问文件夹 / 敏感目录警示.
struct DialogsModifier: ViewModifier {
    @EnvironmentObject var model: AppModel

    func body(content: Content) -> some View {
        content.alert(title, isPresented: Binding(get: { model.dialog != nil }, set: { if !$0 { dismiss() } }), presenting: model.dialog) { d in
            switch d {
            case .activeTerminal(let rt, let action, let vm):
                Button("取消", role: .cancel) {}
                Button(action.rawValue, role: .destructive) { model.performPowerAction(action, for: rt, vm: vm) }
            case .lowDiskSpaceStart(let rt, _, let action):
                Button("取消", role: .cancel) {}
                Button(Self.continueStart) { model.confirmLowDiskSpaceStart(rt, action: action) }
            case .reset(let rt):
                Button("取消", role: .cancel) {}
                Button("重置", role: .destructive) { model.reset(rt) }
                Button(Self.resetBackupAction) { model.sheet = .exportBackup(rt) }
            case .delete(let rt):
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) { model.delete(rt) }
            case .repairPluginSettings(let rt, let repair):
                Button("取消", role: .cancel) {}
                Button(Self.repairPluginSettingsAction, role: .destructive) { model.delete(rt, repairing: repair) }
            case .folderWarning(let rt, let snap, let warning, let alias):
                Button("取消", role: .cancel) {}
                Button(warning.confirm, role: warning.sensitive == nil ? nil : .destructive) {
                    model.addFolder(snap, to: rt, sensitiveAck: warning.sensitive != nil, alias: alias)
                }
            case .error:
                Button("好", role: .cancel) {}
            case .recoveryError:
                Button(Self.revealAction) { model.revealRecoveryAccounts() }
                Button("好", role: .cancel) {}
            case .desktopGrant(let prompt):
                Button("取消", role: .cancel) {}
                if prompt.action != .overview {
                    Button(DesktopAppUX.environmentOnly) { model.acceptDesktopGrant(prompt, allow: false) }
                        .keyboardShortcut(.defaultAction)
                }
                Button(prompt.confirm) { model.acceptDesktopGrant(prompt, allow: true) }
            case .desktopOpen(let prompt):
                Button("取消", role: .cancel) {}
                if prompt.kind == .chooseUpdate {
                    if prompt.allowCurrent {
                        Button("打开当前版本") { model.acceptDesktopOpen(prompt, install: false) }
                    }
                    Button("更新并打开") { model.acceptDesktopOpen(prompt, install: true) }
                } else if prompt.needsRestart {
                    Button("重启并安装") { model.acceptDesktopOpen(prompt, install: true) }
                } else {
                    Button("安装并打开") { model.acceptDesktopOpen(prompt, install: true) }
                }
            case .flagExitIP(let prompt):
                Button("取消", role: .cancel) {}
                Button("仅标记") { model.commitFlagExitIP(prompt, pauseAffected: false) }
                Button("标记并暂停这些环境联网", role: .destructive) { model.commitFlagExitIP(prompt, pauseAffected: true) }
            }
        } message: { d in
            switch d {
            case .activeTerminal: Text(Self.activeTerminalMessage)
            case .lowDiskSpaceStart(_, let bytes, _): Text(Self.lowSpaceMessage(bytes))
            case .reset: Text(Self.resetMessage)
            case .delete: Text(Self.deleteMessage)
            case .repairPluginSettings: Text(Self.repairPluginSettingsMessage)
            case .folderWarning(_, _, let w, _): Text(w.message)
            case .error(let m), .recoveryError(let m): Text(m)
            case .desktopGrant(let prompt):
                Text(DesktopAppUX.grantMessage(prompt.runtime.config.displayName))
            case .desktopOpen(let prompt):
                Text(prompt.message)
            case .flagExitIP(let prompt):
                Text(prompt.message)
            }
        }
    }

    private func dismiss() { model.dialog = nil }

    /// Keep the scope of data loss explicit.
    static let activeTerminalMessage = "有活动终端，此操作会结束正在运行的任务。"
    static func confirmationTitle(_ action: String, _ object: String) -> String { "\(action)「\(object)」？" }
    static let continueStart = "继续启动"
    static func lowSpaceMessage(_ bytes: UInt64) -> String {
        "Mac 可用空间仅剩 \(HostDiskSpaceGuard.formatGiB(bytes))。继续启动可能导致文件无法保存，建议先释放空间。"
    }
    static let resetMessage = "将清空环境内文件和登录状态，保留网络配置和项目文件夹授权。" + DesktopAppUX.backupExclusions
    static let resetBackupAction = "先导出备份…"
    static let deleteMessage = "此环境及其中的文件将永久删除，不可恢复。Mac 上已授权的项目文件夹会保留。" + DesktopAppUX.backupExclusions
    static let repairPluginSettingsAction = "修复并删除"
    static let repairPluginSettingsMessage = "此环境的扩展设置已损坏，经核对属于此环境。"
        + "修复会停用此环境的全部扩展，随后删除此环境及其中的文件。只清理此环境的扩展凭据，其他环境不受影响。"
    /// Generic error alert: the message names the operation (e.g. 「重启失败：…」).
    static let errorTitle = "操作失败"
    static let recoveryTitle = "需要恢复环境"
    static let revealAction = "在访达中显示"

    private var title: String {
        switch model.dialog {
        case .activeTerminal(let rt, let action, _)?: return Self.confirmationTitle(action.rawValue, rt.config.displayName)
        case .lowDiskSpaceStart(let rt, _, _)?: return Self.confirmationTitle("启动", rt.config.displayName)
        case .reset(let rt)?: return Self.confirmationTitle("重置", rt.config.displayName)
        case .delete(let rt)?: return Self.confirmationTitle("删除", rt.config.displayName)
        case .repairPluginSettings(let rt, _)?: return Self.confirmationTitle("修复扩展设置并删除", rt.config.displayName)
        case .folderWarning(_, _, let warning, _)?: return warning.title
        case .error?: return Self.errorTitle
        case .recoveryError?: return Self.recoveryTitle
        case .desktopGrant?: return DesktopAppUX.grantTitle
        case .desktopOpen(let prompt)?: return prompt.title
        case .flagExitIP(let prompt)?: return prompt.title
        case nil: return ""
        }
    }
}

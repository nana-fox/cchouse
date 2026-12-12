import CCHCore
import SwiftUI

enum AccountErrorPresentation {
    static func message(_ error: Error) -> String {
        switch error as? AccountStore.StoreError {
        case .idMismatch(let directory, let account):
            return "账号目录「\(directory)」与其中的账号「\(account)」不匹配。请在访达中核对原件。"
        case .lockViolation(let id, _):
            return "账号「\(id)」已锁定为独立代理，当前网络配置不一致。请恢复原有的网络配置。"
        case .illegalTransition(let from, let to):
            let names = Dictionary(uniqueKeysWithValues: NodeSheetSpec.modeOptions.map { ($0.mode, $0.title) })
            return "无法从「\(names[from] ?? "")」切换到「\(names[to] ?? "")」。"
        case .bindingRequired:
            return "请先绑定网络，再切换模式。"
        case .missingNode:
            return "请为独立代理账号填写代理链接。"
        default:
            return String(describing: error)
        }
    }
}

/// Native alerts for 关机 / 重置 / 删除 / 允许访问文件夹 / 敏感目录警示.
struct DialogsModifier: ViewModifier {
    @EnvironmentObject var model: AppModel

    func body(content: Content) -> some View {
        content.alert(title, isPresented: Binding(get: { model.dialog != nil }, set: { if !$0 { dismiss() } }), presenting: model.dialog) { d in
            switch d {
            case .changeTier(let rt, let tier, let generation):
                Button("取消", role: .cancel) {}
                Button("改为\(tier.label)账号") { model.confirmTierChange(rt, to: tier, generation: generation) }
            case .activeTerminal(let rt, let action, let vm):
                Button("取消", role: .cancel) {}
                Button(action.rawValue) { model.performPowerAction(action, for: rt, vm: vm) }
            case .reset(let rt):
                Button("取消", role: .cancel) {}
                Button("重置", role: .destructive) { model.reset(rt) }
                Button(Self.resetBackupAction) { model.sheet = .exportBackup(rt) }
            case .delete(let rt):
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) { model.delete(rt) }
            case .folderWarning(let rt, let snap, _, let alias):
                Button("取消", role: .cancel) {}
                Button("仍然添加", role: .destructive) { model.addFolder(snap, to: rt, sensitiveAck: true, alias: alias) }
            case .error:
                Button("好", role: .cancel) {}
            case .recoveryError:
                Button("在访达中显示") { model.revealRecoveryAccounts() }
                Button("好", role: .cancel) {}
            case .desktopOpen(let prompt):
                Button("取消", role: .cancel) {}
                if prompt.kind == .chooseUpdate {
                    if prompt.allowCurrent {
                        Button("打开当前版本") { model.acceptDesktopOpen(prompt, install: false) }
                    }
                    Button("更新并打开") { model.acceptDesktopOpen(prompt, install: true) }
                } else {
                    Button("安装并打开") { model.acceptDesktopOpen(prompt, install: true) }
                }
            }
        } message: { d in
            switch d {
            case .changeTier(_, let tier, _):
                Text(tier == .standard ? "会占用更多内存，下次开机生效。" : "下次开机生效，届时无法使用桌面应用。")
            case .activeTerminal: Text(Self.activeTerminalMessage)
            case .reset: Text(Self.resetMessage)
            case .delete: Text(Self.deleteMessage)
            case .folderWarning(_, _, let w, _): Text(w.message)
            case .error(let m), .recoveryError(let m): Text(m)
            case .desktopOpen(let prompt):
                Text(prompt.message)
            }
        }
    }

    private func dismiss() { model.dialog = nil }

    /// Keep the scope of data loss explicit.
    static let activeTerminalMessage = "有活动终端，此操作会结束正在运行的任务。"
    static func confirmationTitle(_ action: String, _ object: String) -> String { "\(action)「\(object)」？" }
    static let resetMessage = "将清空账号内文件和登录状态，保留网络设置和项目文件夹授权。" + DesktopAppUX.backupExclusions
    static let resetBackupAction = "先导出备份…"
    static let deleteMessage = "此账号及其中的文件将永久删除，不可恢复。Mac 上已授权的项目文件夹会保留。" + DesktopAppUX.backupExclusions
    /// Generic error alert: the message names the operation (e.g. 「重启失败：…」).
    static let errorTitle = "操作失败"

    private var title: String {
        switch model.dialog {
        case .activeTerminal(let rt, let action, _)?: return Self.confirmationTitle(action.rawValue, rt.config.displayName)
        case .reset(let rt)?: return Self.confirmationTitle("重置", rt.config.displayName)
        case .delete(let rt)?: return Self.confirmationTitle("删除", rt.config.displayName)
        case .folderWarning?: return "共享敏感目录？"
        case .error?: return Self.errorTitle
        case .recoveryError?: return "需要恢复账号"
        case .changeTier(let rt, let tier, _)?: return "将「\(rt.config.displayName)」改为\(tier.label)账号？"
        case .desktopOpen(let prompt)?: return prompt.title
        case nil: return ""
        }
    }
}

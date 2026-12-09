import CCHCore
import SwiftUI

/// Native alerts for 关机 / 重置 / 删除 / 允许访问文件夹 / 敏感目录警示.
struct DialogsModifier: ViewModifier {
    @EnvironmentObject var model: AppModel

    func body(content: Content) -> some View {
        content.alert(model.interfaceText(title), isPresented: Binding(get: { model.dialog != nil }, set: { if !$0 { dismiss() } }), presenting: model.dialog) { d in
            switch d {
            case .shutdown(let rt):
                Button(model.interfaceText("取消"), role: .cancel) {}
                Button(Self.shutdownAction) { model.shutdown(rt) }
            case .reset(let rt):
                Button(model.interfaceText("取消"), role: .cancel) {}
                Button(model.interfaceText("重置"), role: .destructive) { model.reset(rt) }
                Button(Self.resetBackupAction) { model.sheet = .exportBackup(rt) }
            case .delete(let rt):
                Button(model.interfaceText("取消"), role: .cancel) {}
                Button(model.interfaceText("删除"), role: .destructive) { model.delete(rt) }
            case .folderWarning(let rt, let snap, _, let alias):
                Button(model.interfaceText("取消"), role: .cancel) {}
                Button(model.interfaceText("仍然添加"), role: .destructive) { model.addFolder(snap, to: rt, sensitiveAck: true, alias: alias) }
            case .error:
                Button(model.interfaceText("好"), role: .cancel) {}
            case .recoveryError:
                Button(model.interfaceText("在访达中显示")) { model.revealRecoveryAccounts() }
                Button(model.interfaceText("好"), role: .cancel) {}
            }
        } message: { d in
            switch d {
            case .shutdown: Text(model.interfaceText(Self.shutdownMessage))
            case .reset: Text(model.interfaceText(Self.resetMessage))
            case .delete: Text(model.interfaceText(Self.deleteMessage))
            case .folderWarning(_, _, let w, _): Text(InterfaceTranslation.folderWarning(w, localize: model.interfaceText))
            case .error(let m), .recoveryError(let m): Text(model.interfaceText(m))
            }
        }
    }

    private func dismiss() { model.dialog = nil }

    /// One sentence per alert. Keep the scope of data loss explicit.
    static let shutdownMessage = "会结束正在运行的任务。"
    static let shutdownAction = "关机"
    static func shutdownTitle(_ name: String) -> String { "关机「\(name)」？" }
    static let resetMessage = "将清空账号内文件与登录，代理与共享文件夹保留。"
    static let resetBackupAction = "先导出备份…"
    static let deleteMessage = "不可恢复。Mac 上的文件不受影响。"
    /// Generic error alert: the message names the operation (e.g. 「重启失败：…」).
    static let errorTitle = "操作失败"

    private var title: String {
        switch model.dialog {
        case .shutdown(let rt)?: return model.interfaceFormat("关机「%@」？", arguments: [rt.config.displayName])
        case .reset(let rt)?: return model.interfaceFormat("重置 %@？", arguments: [String(describing: (rt.config.displayName))])
        case .delete(let rt)?: return model.interfaceFormat("删除 %@？", arguments: [String(describing: (rt.config.displayName))])
        case .folderWarning?: return "共享敏感目录？"
        case .error?: return Self.errorTitle
        case .recoveryError?: return "需要恢复账号"
        case nil: return ""
        }
    }
}

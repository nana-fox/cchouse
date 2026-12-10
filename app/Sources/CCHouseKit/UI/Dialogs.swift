import CCHCore
import SwiftUI

/// Native alerts for 关机 / 重置 / 删除 / 允许访问文件夹 / 敏感目录警示.
struct DialogsModifier: ViewModifier {
    @EnvironmentObject var model: AppModel

    func body(content: Content) -> some View {
        content.alert(title, isPresented: Binding(get: { model.dialog != nil }, set: { if !$0 { dismiss() } }), presenting: model.dialog) { d in
            switch d {
            case .shutdown(let rt):
                Button("取消", role: .cancel) {}
                Button(Self.shutdownAction) { model.shutdown(rt) }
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
                    Button("打开") { model.acceptDesktopOpen(prompt, install: true) }
                }
            }
        } message: { d in
            switch d {
            case .shutdown: Text(Self.shutdownMessage)
            case .reset: Text(Self.resetMessage)
            case .delete: Text(Self.deleteMessage)
            case .folderWarning(_, _, let w, _): Text(w.message)
            case .error(let m), .recoveryError(let m): Text(m)
            case .desktopOpen(let prompt):
                if prompt.kind == .firstInstall { Text(DesktopAppUX.permissionNote) }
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
        case .shutdown(let rt)?: return Self.shutdownTitle(rt.config.displayName)
        case .reset(let rt)?: return "重置 \(rt.config.displayName)？"
        case .delete(let rt)?: return "删除 \(rt.config.displayName)？"
        case .folderWarning?: return "共享敏感目录？"
        case .error?: return Self.errorTitle
        case .recoveryError?: return "需要恢复账号"
        case .desktopOpen(let prompt)?: return prompt.title
        case nil: return ""
        }
    }
}

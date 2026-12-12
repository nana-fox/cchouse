extension AccountTxn.Kind {
    var status: String {
        switch self {
        case .create: return "正在创建账号…"
        case .delete: return "正在删除账号…"
        case .bind: return "正在切换到代理…"
        case .reset: return "正在重置账号环境…"
        case .restart: return "正在重启账号环境…"
        case .exportBackup: return "正在导出备份…"
        case .restore: return "正在恢复登录态…"
        case .configurePlugin: return "正在更新扩展…"
        case .desktopApps: return "正在处理桌面应用…"
        }
    }
}

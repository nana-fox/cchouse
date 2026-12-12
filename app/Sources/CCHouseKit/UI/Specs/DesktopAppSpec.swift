import CCHCore
import Foundation

struct DesktopAppRowSpec: Equatable, Codable {
    enum Open: String, Codable { case disabled, progress, reconnect, current, firstInstall, chooseUpdate }
    enum Exit: String, Codable { case hidden, disabled, available, progress }
    enum Work: String { case opening, installing, upgrading, exiting }
    enum Failure: Equatable {
        case install, upgrade, open, exit, stopUnverified, space(UInt64)
    }

    struct Facts {
        var reconnect = false
        var removing = false
        var installed = false
        var knownActive = false
        var hasWindow = false
        var canExit = false
        var work: Work?
        var failure: Failure?
        var libraryUnreadable = false
        var recordUnreadable = false
        var revoked = false
        var operation: String?
        var restartRequired = false
        var memoryRequired = false
        var network: String?
        var environment: String?
        var waiting: String?
        var authorization: String?
        var update = false
        var stopped = false
        var reinstall = false
    }

    let text: String
    let open: Open
    let exit: Exit
    let red: Bool
    let help: String?

    static func derive(_ f: Facts) -> Self {
        let exit: Exit = if f.work == .exiting { .progress }
            else if f.knownActive { f.canExit ? .available : .disabled }
            else { .hidden }
        func row(_ text: String, _ open: Open = .disabled, red: Bool = false, help: String? = nil) -> Self {
            let status = exit == .disabled ? "\(text) · 退出暂不可用" : text
            return .init(text: status, open: open, exit: exit, red: red, help: help)
        }
        if f.reconnect, f.operation == nil { return row("桌面连接失败", .reconnect, red: true) }
        if f.removing { return row("正在移除…") }
        if f.work == .exiting { return row("正在退出…") }
        if f.failure == .stopUnverified { return row("无法确认已退出", red: true, help: "确认连接后重试，或关机。") }
        if f.failure == .exit { return row("退出失败", red: true, help: "可重试退出，或关机。") }
        if f.work == .installing { return row("正在装入…", .progress) }
        if f.work == .upgrading { return row("正在更新…", .progress) }
        if f.libraryUnreadable { return row("应用库无法读取", red: true) }
        if f.recordUnreadable { return row("应用状态无法读取", red: true) }
        if f.revoked {
            return row("此版本已停用", f.update && !f.knownActive && f.operation == nil &&
                       !f.restartRequired && !f.memoryRequired && f.network == nil &&
                       f.environment == nil && f.waiting == nil ? .chooseUpdate : .disabled)
        }
        if let operation = f.operation { return row(operation) }
        if f.restartRequired { return row("重启此账号后可用") }
        if f.memoryRequired { return row("需标准账号（6 GB）") }
        if let network = f.network { return row(network) }
        if let environment = f.environment { return row(environment, help: environment == DesktopAppUX.legacy ? nil : "请重启此账号后再试。") }
        if let waiting = f.waiting { return row(waiting) }
        if case .space(let bytes) = f.failure {
            let amount = String(format: "%.1f GB", locale: Locale(identifier: "en_US_POSIX"), ceil(Double(bytes) / 100_000_000) / 10)
            return row("空间不足（需 \(amount)）", f.installed ? .current : .disabled, red: true)
        }
        if f.work == .opening { return row("正在打开…", .progress) }
        if f.failure == .install { return row("装入失败", f.authorization == nil ? .firstInstall : .disabled, red: true) }
        if f.failure == .upgrade { return row("更新失败", f.update && !f.knownActive ? .chooseUpdate : .disabled, red: true) }
        if f.failure == .open { return row("打开失败", f.installed ? .current : .disabled, red: true) }
        if let authorization = f.authorization { return row(authorization, f.installed ? .current : .disabled) }
        if f.knownActive {
            let status = f.hasWindow ? "运行中" : "窗口已关闭"
            return row(f.update ? "\(status) · 有可用更新" : status, .current)
        }
        if f.update { return row("有可用更新", .chooseUpdate) }
        if f.stopped { return row("账号已关机", f.installed ? .current : .firstInstall) }
        if f.installed { return row("未运行", .current) }
        return row(f.reinstall ? "首次打开时重新装入" : "首次打开时装入账号", .firstInstall)
    }
}

enum DesktopAppUX {
    static let name = "Claude Desktop"
    static let legacy = "请更新运行环境后新建账号"
    static let unsupported = "当前版本或运行环境不支持此应用"
    static let backupExclusions = "加密备份不含桌面应用资料、服务扩展数据和账号内的其他文件，请先另存。"
    static let downloadNote = "下载到本机，首次打开时装入账号。"
    static let removeNote = "所有账号将移除此应用，账号内的应用资料会保留。"
    static let permissionNote = "应用可访问此账号环境中的浏览器、Claude Code 数据及已授权的项目文件夹。"

    static func exportRefusal(runningVM: Bool, installed: Bool, active: Bool, canExit: Bool, hasControl: Bool,
                              stopUnverified: Bool) -> String? {
        guard runningVM else { return nil }
        if stopUnverified || (installed && !hasControl) || (active && !canExit) { return "无法确认桌面应用已退出，请先将此账号关机再导出。" }
        if active { return "请先退出桌面应用，再导出备份。" }
        return nil
    }

    static func listingError(_ error: Error) -> String {
        if error is DesktopArtifactStore.DownloadTimeout { return "读取应用列表超时" }
        return switch error as? DesktopAppError {
        case .invalidDocument, .invalidSignature: "签名无效"
        case .expired: "应用列表已过期"
        case .rollback: "列表版本回退"
        case .corruptState: "应用列表状态损坏"
        default: "无法连接"
        }
    }

    static func actionError(_ error: Error) -> String {
        if error is DesktopArtifactStore.DownloadTimeout { return "下载超时，请重试" }
        if error is URLError { return "无法联网，请确认这台 Mac 已联网后重试" }
        if error as? PluginStoreError == .invalidDownload { return "下载响应异常，请重试" }
        if error is DesktopArtifactStore.InsufficientSpace { return "空间不足" }
        if let code = error as? DesktopGuest.Code {
            switch code {
            case .needsRestart: return "重启此账号后可用"
            case .insufficientSpace: return "空间不足"
            case .keyringUnavailable: return "登录钥匙环不可用，请重启此账号"
            case .stopUnverified: return "无法确认已退出"
            case .busy: return "账号操作进行中"
            default: return "应用暂不可用"
            }
        }
        switch error as? DesktopAppError {
        case .insufficientSpace: return "空间不足"
        case .busy: return "账号操作进行中"
        case .corruptState: return "应用状态无法读取"
        case .expired: return "应用列表已过期"
        case .invalidArtifact: return "安装包校验失败，请重试"
        case .authorizationChanged: return "应用列表已更新"
        default: return "应用暂不可用"
        }
    }
}

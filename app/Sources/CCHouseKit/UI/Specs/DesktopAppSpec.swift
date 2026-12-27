import CCHCore
import Foundation

struct DesktopAppRowSpec: Equatable, Codable {
    enum Open: String, Codable { case disabled, progress, reconnect, current, firstInstall, chooseUpdate }
    enum Exit: String, Codable { case hidden, disabled, available, progress }
    enum Work: String { case opening, installing, upgrading, exiting }
    enum SpaceFailure: Equatable {
        enum CheckScope: Equatable { case mac, account }

        case mac(requiredBytes: UInt64)
        case accountBytes(requiredBytes: UInt64)
        case accountInodes(requiredInodes: UInt64)
        case accountBytesAndInodes(requiredBytes: UInt64, requiredInodes: UInt64)
        case checkFailed(CheckScope)
    }

    enum Failure: Equatable {
        case install, upgrade, open, keyringTimeout, exit, stopUnverified, space(SpaceFailure)
    }

    struct Facts {
        var reconnect = false
        var removing = false
        var installed = false
        var knownActive = false
        var hasWindow = false
        var canExit = false
        var work: Work?
        var progressText: String?
        var failure: Failure?
        var libraryUnreadable = false
        var diskMismatch = false
        var canGrant = false
        var grantScheduled = false
        var installationIncomplete = false
        var installationConflict = false
        var recordUnreadable = false
        var revoked = false
        var operation: String?
        var restartRequired = false
        var memoryRequired = false
        var network: String?
        var environment: String?
        var upgradeModifiedPaths: [String] = []
        var waiting: String?
        var recheckingCatalog = false
        var authorization: String?
        var upgradeInstall = false
        var update = false
        var stopped = false
        var reinstall = false
    }

    enum Remedy: Equatable, Codable {
        case bind
        case start
        case restart
        case shutdown
        case grantDesktop, scheduleDesktop
        case exportBackup
        case checkUpdate
        case reload
        case retryBase
        case recheckCatalog
        case retryUpgrade
        case openBrowser
        case revealUpgradeLog

        var title: String {
            switch self {
            case .bind: "绑定网络"
            case .start: "启动"
            case .restart: "重启"
            case .shutdown: "关机"
            case .grantDesktop: "允许使用"
            case .scheduleDesktop: "下次关机后启用"
            case .exportBackup: "导出备份…"
            case .checkUpdate: "检查更新"
            case .reload, .retryBase, .retryUpgrade: "重试"
            case .recheckCatalog: "重新检查"
            case .openBrowser: "使用浏览器"
            case .revealUpgradeLog: "查看日志"
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(title)
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            switch value {
            case "绑定网络": self = .bind
            case "启动": self = .start
            case "重启": self = .restart
            case "关机": self = .shutdown
            case "允许使用": self = .grantDesktop
            case "下次关机后启用": self = .scheduleDesktop
            case "导出备份…": self = .exportBackup
            case "检查更新": self = .checkUpdate
            case "重试": self = .reload
            case "重新检查": self = .recheckCatalog
            case "使用浏览器": self = .openBrowser
            case "查看日志": self = .revealUpgradeLog
            default:
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown Remedy: \(value)")
            }
        }
    }

    let remedy: Remedy?
    let secondaryRemedy: Remedy?
    let text: String
    let note: String?
    let open: Open
    let exit: Exit
    let red: Bool
    let help: String?

    static func derive(_ f: Facts) -> Self {
        let exit: Exit = if f.work == .exiting { .progress }
            else if f.knownActive { f.canExit ? .available : .disabled }
            else { .hidden }
        func row(_ text: String, _ open: Open = .disabled, red: Bool = false, help: String? = nil,
                 note: String? = nil, remedy: Remedy? = nil, secondaryRemedy: Remedy? = nil) -> Self {
            .init(remedy: remedy, secondaryRemedy: secondaryRemedy, text: text, note: note, open: open, exit: exit, red: red, help: help)
        }
        if f.reconnect, f.operation == nil, !f.diskMismatch { return row("无法连接到应用", .reconnect, red: true) }
        if f.removing { return row("正在移除…") }
        if f.work == .exiting { return row("正在退出…") }
        if f.failure == .stopUnverified { return row("无法确认已退出", red: true, help: "确认连接后重试，或关机。") }
        if f.failure == .exit { return row("退出失败", red: true, help: "可重试退出，或关机。") }
        if f.work == .installing { return row(f.progressText ?? "正在安装…", .progress) }
        if f.work == .upgrading { return row(f.progressText ?? "正在更新…", .progress) }
        if f.diskMismatch, f.operation == nil {
            if f.canGrant {
                if f.grantScheduled { return row("已安排，下次关机后启用") }
                return row("需要重新允许 Claude Desktop", remedy: f.stopped ? .grantDesktop : .scheduleDesktop)
            }
            return row(DesktopAppUX.diskMismatch, red: true, note: DesktopAppUX.diskMismatchScope,
                       remedy: f.stopped ? .exportBackup : .shutdown)
        }
        if f.libraryUnreadable { return row(DesktopAppUX.libraryUnreadable, red: true, remedy: .reload) }
        if f.recordUnreadable { return row("应用状态无法读取", red: true) }
        if f.installationIncomplete {
            return row("应用安装未完成，暂不可用", note: "请稍后再试。")
        }
        if f.installationConflict {
            return row("无法核对已安装的版本", red: true, note: "请保留当前环境并联系支持。")
        }
        if f.revoked {
            return row("此版本已停用", f.update && !f.knownActive && f.operation == nil &&
                       !f.restartRequired && !f.memoryRequired && f.network == nil &&
                       f.environment == nil && f.waiting == nil ? .chooseUpdate : .disabled)
        }
        if let operation = f.operation { return row(operation) }
        if f.restartRequired { return row("重启环境后可用", remedy: .restart) }
        if f.memoryRequired { return row("环境内存不足") }
        if let network = f.network { return row(network, remedy: network == DesktopAppUX.binding ? .bind : nil) }
        if f.environment == DesktopAppUX.keyringUnavailable {
            // Guest-reported startup also maps to .opening, but has no host readiness progress.
            if f.work == .opening, f.progressText == DesktopAppUX.opening { return row(DesktopAppUX.opening, .progress) }
            if f.failure == .keyringTimeout {
                return row("登录钥匙环不可用，请重启环境后重试", red: true, remedy: .restart)
            }
        }
        if let environment = f.environment {
            return deriveLegacyOrEnvironment(environment, facts: f, row: row)
        }
        if f.recheckingCatalog { return row("正在检查版本…", .progress) }
        if let waiting = f.waiting { return row(waiting) }
        if case .space(let space) = f.failure {
            let presentation = DesktopAppUX.spacePresentation(space)
            return row(presentation.text, f.installed ? .current : .disabled, red: true, note: presentation.note)
        }
        if f.work == .opening { return row(f.progressText ?? DesktopAppUX.opening, .progress) }
        if f.failure == .install { return row("安装失败", f.authorization == nil ? .firstInstall : .disabled, red: true) }
        if f.failure == .upgrade { return row("更新失败", f.update && !f.knownActive ? .chooseUpdate : .disabled, red: true) }
        if f.failure == .keyringTimeout {
            return row("等待登录钥匙环超时，请重新打开", f.installed ? .current : .disabled, red: true)
        }
        if f.failure == .open { return row("打开失败", f.installed ? .current : .disabled, red: true) }
        if let authorization = f.authorization {
            if f.installed { return row(authorization, .current) }
            if DesktopAppUX.isLegacyOrUpgradeStatus(authorization) {
                return deriveLegacyOrEnvironment(authorization, facts: f, row: row)
            }
            let remedy: Remedy? = switch authorization {
            case ExtensionsSheetSpec.updateRequired: .checkUpdate
            case "应用列表已过期", "暂时无法验证应用列表": .recheckCatalog
            case DesktopAppUX.unsupported: .recheckCatalog
            default: nil
            }
            return row(authorization, remedy: remedy)
        }
        if f.upgradeInstall {
            return row(f.stopped ? DesktopAppUX.upgradeInstallStopped : DesktopAppUX.upgradeInstallRunning, .firstInstall)
        }
        if f.knownActive {
            let status = f.hasWindow ? "运行中" : "后台运行中"
            return row(f.update ? "退出后可更新" : status, .current)
        }
        if f.update { return row("有可用更新", .chooseUpdate) }
        if f.stopped { return row("环境已关机", f.installed ? .current : .firstInstall) }
        if f.installed { return row("未运行", .current) }
        return row(f.reinstall ? "打开时重新安装" : "打开时安装", .firstInstall)
    }

    private static func deriveLegacyOrEnvironment(
        _ status: String,
        facts f: Facts,
        row: (String, Open, Bool, String?, String?, Remedy?, Remedy?) -> Self
    ) -> Self {
        let baseError = DesktopAppUX.isBaseUpdateError(status)
        if baseError {
            return row(status, .disabled, true, nil, nil, .retryBase, nil)
        }
        switch status {
        case DesktopAppUX.legacy:
            return row(status, .disabled, false, nil, DesktopAppUX.legacyNote, .exportBackup, nil)
        case DesktopAppUX.baseUpdating:
            return row(status, .disabled, false, nil, nil, f.stopped ? nil : .shutdown, nil)
        case DesktopAppUX.autoUpgradeStopped:
            return row(status, .disabled, false, nil, nil, .start, nil)
        case DesktopAppUX.autoUpgradeRunning:
            return row(status, .disabled, false, nil, nil, .restart, nil)
        case DesktopAppUX.upgradeSkippedModified:
            return row(status, .disabled, false, nil,
                       DesktopAppUX.upgradeSkippedModifiedNote(paths: f.upgradeModifiedPaths),
                       .retryUpgrade, .openBrowser)
        case DesktopAppUX.upgradeSkippedFailed:
            return row(status, .disabled, true, nil, nil, .retryUpgrade, .revealUpgradeLog)
        default:
            return row(status, .disabled, false, nil, nil, .restart, nil)
        }
    }
}

enum DesktopAppUX {
    static let opening = "正在打开…"
    static let keyringUnavailable = "登录钥匙环不可用"
    static let shortName = "Claude"
    static let name = "Claude Desktop"
    static let binding = "需绑定独立网络"
    static let legacy = "这个环境建得较早，暂时装不了"
    static let legacyNote = "可先导出备份，再恢复到新环境以使用桌面应用。"
    static let createAccountFirst = "新建环境后可安装"
    static let legacyAccountsOnly = "现有环境建得较早，新建或恢复环境后可安装"
    static let baseUpdating = "所有环境关机后，系统组件会自动完成更新"
    static let baseUpdateFailed = "系统组件更新失败，请重试"
    static let baseUpdateInsufficientSpacePrefix = "Mac 空间不足，系统组件更新已暂停"

    static func baseUpdateInsufficientSpace(required: UInt64, available: UInt64) -> String {
        guard required > available else { return baseUpdateInsufficientSpacePrefix }
        return "\(baseUpdateInsufficientSpacePrefix)（还需 \(formatGB(required - available))）"
    }

    static func isBaseUpdateError(_ text: String) -> Bool {
        text == baseUpdateFailed || text.hasPrefix(baseUpdateInsufficientSpacePrefix)
    }

    static func isLegacyOrUpgradeStatus(_ text: String) -> Bool {
        isBaseUpdateError(text) || [
            legacy, baseUpdating, autoUpgradeStopped, autoUpgradeRunning,
            upgradeSkippedModified, upgradeSkippedFailed
        ].contains(text)
    }

    static let autoUpgradeStopped = "启动环境后自动更新，之后可安装"
    static let autoUpgradeRunning = "重启环境后可安装"
    static let upgradeInstallStopped = "更新系统后安装"
    static let upgradeInstallRunning = "重启更新后安装"
    static let upgradeSkippedModified = "环境内系统文件被改过，已跳过自动更新"
    static let upgradeSkippedFailed = "自动更新未完成，暂无法安装"
    static let unsupported = "暂无兼容版本"
    static let grantFailure = "未能启用 Claude Desktop，请在概览中重试。"
    static let grantAndStart = "允许并启动"
    static let environmentOnly = "仅启动环境"
    static let grantTitle = "允许此环境使用 Claude Desktop？"
    static func grantMessage(_ account: String) -> String {
        "无法核对「\(account)」以前的应用记录。允许后，Claude Desktop 可在当前环境中使用。现有资料会保留，打开前会重新检查应用。" + permissionNote
    }
    /// The usual cause on an external volume: a parent directory that others in the group may write to.
    static let libraryUnreadable = "无法读取已安装的应用，请检查数据目录和上级目录的权限"
    static let diskMismatch = "环境磁盘与桌面应用登记不一致，请关机后导出备份，再恢复到新环境。"
    static let diskMismatchScope = "备份保留环境配置、已有的 Claude Code 和浏览器资料，不包含桌面应用资料。"
    static let diskMismatchOnlineExportRefusal = "环境磁盘与桌面应用登记不一致，请先将此环境关机再导出备份。"
    static let backupExclusions = "加密备份不含桌面应用资料、服务扩展数据和环境内的其他文件，请先另存。"
    static let removeNote = "所有环境将移除此应用，环境内的应用资料会保留。"
    static let permissionNote = "应用可访问此环境中的浏览器、Claude Code 数据及已授权的项目文件夹。"
    static let restartForMemoryNote = "需要重启此环境以增加内存，请先保存工作。"

    static func restartNote(account: String) -> String {
        "需要重启 \(account)（约 1 分钟），请先保存工作。"
    }

    static let stoppedUpgradeNote = "首次安装会先更新系统组件（约 1 分钟）。"

    static func upgradeSkippedModifiedNote(paths: [String]) -> String {
        if paths.isEmpty {
            return "可在终端恢复被修改的系统文件后重试，或继续使用浏览器。"
        }
        return "检测到变更：\(paths.joined(separator: "、"))。恢复默认文件后可重试，或继续使用浏览器。"
    }

    static func downloadProgressText(_ progress: DesktopArtifactStore.DownloadProgress) -> String {
        guard progress.totalBytes > 0 else { return "正在下载…" }
        let clamped = min(progress.receivedBytes, progress.totalBytes)
        let pct = Int((Double(clamped) * 100.0 / Double(progress.totalBytes)).rounded())
        return "正在下载 \(min(max(pct, 0), 100))%"
    }

    static func exportRefusal(runningVM: Bool, installed: Bool, active: Bool, canExit: Bool, hasControl: Bool,
                              stopUnverified: Bool, diskMismatch: Bool = false, recordUnreadable: Bool = false) -> String? {
        guard runningVM else { return nil }
        if diskMismatch { return diskMismatchOnlineExportRefusal }
        if stopUnverified || recordUnreadable || (installed && !hasControl) || (active && !canExit) {
            return "无法确认桌面应用已退出，请先将此环境关机再导出。"
        }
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

    static func formatGB(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", locale: Locale(identifier: "en_US_POSIX"), ceil(Double(bytes) / 100_000_000) / 10)
    }

    static func spacePresentation(_ failure: DesktopAppRowSpec.SpaceFailure) -> (text: String, note: String) {
        switch failure {
        case .mac(let bytes):
            return (
                "Mac 空间不足（需 \(formatGB(bytes))）",
                "请在 Mac 上清理磁盘空间，释放后会自动复查并可重试。"
            )
        case .accountBytes(let bytes):
            return (
                "环境内空间不足（需 \(formatGB(bytes))）",
                "请在此环境的终端或浏览器中清理不需要的文件，释放后会自动复查并可重试。"
            )
        case .accountInodes(let inodes):
            return (
                "环境内可用文件数不足（需 \(inodes) 个）",
                "请在此环境的终端中删除大量小文件或临时目录，释放后会自动复查并可重试。"
            )
        case .accountBytesAndInodes(let bytes, let inodes):
            return (
                "环境内空间不足（需 \(formatGB(bytes))，\(inodes) 个可用文件数）",
                "请在此环境的终端或浏览器中清理不需要的文件与缓存目录，释放后会自动复查并可重试。"
            )
        case .checkFailed(.mac):
            return (
                "空间检测失败",
                "未能读取 Mac 磁盘可用空间，请确认数据目录所在磁盘可访问，恢复后会自动复查并可重试。"
            )
        case .checkFailed(.account):
            return (
                "空间检测失败",
                "未能读取环境内可用空间，请确认环境运行正常或重启环境，恢复后会自动复查并可重试。"
            )
        }
    }

    static func actionError(_ error: Error) -> String {
        if error is DesktopArtifactStore.DownloadTimeout { return "下载超时，请重试" }
        if error is URLError { return "下载中断，请检查本机网络" }
        if error as? PluginStoreError == .invalidDownload { return "下载响应异常，请重试" }
        if let space = error as? DesktopSpaceFailure {
            let presentation = spacePresentation(space.rowFailure)
            return "\(presentation.text)，\(presentation.note)"
        }
        if let code = error as? DesktopGuest.Code {
            switch code {
            case .needsRestart: return "重启环境后可用"
            case .insufficientSpace: return "环境内空间不足，请在此环境的终端或浏览器中清理不需要的文件后重试"
            case .keyringUnavailable: return "登录钥匙环不可用，请重启此环境"
            case .stopUnverified: return "无法确认已退出"
            case .busy: return "环境操作进行中"
            default: return "应用暂不可用"
            }
        }
        switch error as? DesktopAppError {
        case .insufficientSpace: return "空间检测失败，请确认磁盘与环境状态正常后重试"
        case .busy: return "环境操作进行中"
        case .corruptState: return "应用状态无法读取"
        case .expired: return "应用列表已过期"
        case .invalidArtifact: return "安装包校验失败，请重试"
        case .authorizationChanged: return "应用列表已更新"
        default: return "应用暂不可用"
        }
    }
}

extension DesktopSpaceFailure {
    var rowFailure: DesktopAppRowSpec.SpaceFailure {
        switch self {
        case .macSpace(let requiredBytes, _):
            return .mac(requiredBytes: requiredBytes)
        case .accountSpace(let requiredBytes, _, .bytes):
            return .accountBytes(requiredBytes: requiredBytes)
        case .accountSpace(_, let requiredInodes, .inodes):
            return .accountInodes(requiredInodes: requiredInodes)
        case .accountSpace(let requiredBytes, let requiredInodes, .bytesAndInodes):
            return .accountBytesAndInodes(requiredBytes: requiredBytes, requiredInodes: requiredInodes)
        case .checkFailed(target: .host):
            return .checkFailed(.mac)
        case .checkFailed(target: .account):
            return .checkFailed(.account)
        }
    }
}

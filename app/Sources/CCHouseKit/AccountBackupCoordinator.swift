import CCHCore
import Foundation

struct ChromiumPauseLease: Equatable, Sendable {
    var token: String
    var chromiumVersion: String?
    var chromiumMajor: Int?
}

@MainActor
protocol BackupAccountHost: AnyObject {
    var id: AccountID { get }
    var config: AccountConfig { get }
    var vmState: AccountRuntime.VMState { get }
    var lifecycleRefusal: String? { get }

    func beginOperation(_ kind: AccountTxn.Kind) -> AccountTxn.Permit?
    func finishOperation(_ permit: AccountTxn.Permit)
    func registerOperationCancel(_ cancel: (() -> Void)?)
    func refreshRestoreMarkers()
    func ensureRunningForBackup(owner: AccountTxn.Permit, bootNetworkOverride: NetworkMode?, bootText: String?) async throws
    func stopForBackup(owner: AccountTxn.Permit) async
    func provePluginsQuiescentForExport(owner: AccountTxn.Permit) async throws
    func freezeDesktopForExport(owner: AccountTxn.Permit) async throws
    func revalidateDesktopForExport(owner: AccountTxn.Permit) async throws
    func releaseDesktopForExport(owner: AccountTxn.Permit) async throws
    func ensureGuestBuild() async throws -> String?
    func attachTransferShare(_ dir: URL?, readOnly: Bool) async throws
    func chromiumPause(ttlSecs: Int) async throws -> ChromiumPauseLease
    func chromiumResume(leaseToken: String) async throws
    func execGuest(_ cmd: [String], timeout: TimeInterval) async throws -> Int32
}

enum AccountBackupCoordinator {
    static let transferShareName = AttachCwd.reservedShare
    static var guestTransferDir: String { FolderPolicy.guestRoot + "/" + transferShareName }
    static let guestCommandTimeoutSecs = 600
    // Leave time for transfer setup and lease release on either side of execGuest.
    static let chromiumPauseTTLSecs = guestCommandTimeoutSecs + 60

    /// guestd kills a cancelled script outright, so its own cleanup never runs. Bounded, unaffected by the
    /// caller's cancellation, and never replaces the original failure: the next boot or backup sweeps again.
    @MainActor
    static func sweepGuestLeftovers(_ host: any BackupAccountHost) async {
        guard host.vmState == .running else { return }
        await Task { @MainActor in
            let code = try? await host.execGuest(LogicalStateScripts.sweepLeftovers, timeout: 10)
            if code == LogicalStateScripts.leftoversKept { NSLog("cchouse: kept a backup leftover that changed later") }
        }.value
    }

    /// Runs an export or restore script. The timeout shared by all guest commands names no next step.
    @MainActor
    static func runScript(_ command: [String], on host: any BackupAccountHost, timeoutReason: String) async throws -> Int32 {
        do {
            return try await host.execGuest(command, timeout: TimeInterval(guestCommandTimeoutSecs))
        } catch let error as GuestExec.ExecError where error.description == "环境命令超时" {
            throw BackupError.guestFailed(timeoutReason)
        }
    }

    /// Reasons that name the kind of data and the next step, shared by export and restore.
    static func scriptError(_ code: Int32) -> BackupError? {
        let limit: String
        switch code {
        case LogicalStateScripts.claudeTooLarge, LogicalStateScripts.browserTooLarge:
            limit = "解压后超过 \(LogicalStateScripts.defaultMaxArchiveBytes >> 30) GiB"
        case LogicalStateScripts.claudeTooMany, LogicalStateScripts.browserTooMany:
            limit = "中的文件和文件夹合计超过 \(LogicalStateScripts.defaultMaxArchiveEntries / 10000) 万个"
        case LogicalStateScripts.claudeCompressedTooLarge, LogicalStateScripts.browserCompressedTooLarge:
            limit = "压缩后超过 \(BackupContainer.defaultMaxEntryBytes >> 30) GiB"
        case LogicalStateScripts.insufficientSpace:
            return .guestFailed("新环境的磁盘空间不足，用同一份备份重试通常仍会失败。请先在原环境中精简资料并重新导出，再用新的备份恢复。")
        case LogicalStateScripts.claudePathTooLong:
            return .guestFailed("Claude Code 资料中有文件或文件夹的路径过长，无法恢复到其他环境。请在原环境中缩短名称或减少文件夹层级后重新导出。")
        case LogicalStateScripts.browserPathTooLong:
            return .guestFailed("浏览器资料中有文件或文件夹的路径过长，无法恢复到其他环境。请在原环境中清理不需要的网站数据或扩展后重新导出。")
        case LogicalStateScripts.claudeKeepsChanging:
            return .guestFailed("Claude Code 资料在导出期间一直有文件被改名或移动，无法保证完整。请先结束正在运行的任务，或关闭环境后重新导出。")
        case LogicalStateScripts.sourceDiskFull:
            return .guestFailed("原环境的磁盘空间不足，无法整理要备份的资料。请在原环境中清理空间后重新导出。")
        case LogicalStateScripts.hostDiskFull:
            return .guestFailed("Mac 磁盘空间不足，无法整理要备份的资料。请清理 Mac 的空间后重新导出。")
        case LogicalStateScripts.claudeUnreadable, LogicalStateScripts.browserUnreadable:
            let kind = code == LogicalStateScripts.claudeUnreadable ? "Claude Code" : "浏览器"
            return .guestFailed("读取备份中的\(kind)资料时出错，备份本身不一定有问题。请用同一份备份重试，仍然失败时检查 Mac 的磁盘，或换一份备份。")
        case LogicalStateScripts.claudeDamaged, LogicalStateScripts.browserDamaged:
            let kind = code == LogicalStateScripts.claudeDamaged ? "Claude Code" : "浏览器"
            return .guestFailed("备份中的\(kind)资料已损坏，用同一份备份重试仍会失败。请换一份备份，或在原环境重新导出。")
        default:
            return nil
        }
        switch code {
        case LogicalStateScripts.claudeTooLarge, LogicalStateScripts.claudeTooMany, LogicalStateScripts.claudeCompressedTooLarge:
            return .guestFailed("Claude Code 资料\(limit)。请在原环境中另存并清理旧会话后重新导出。")
        default:
            return .guestFailed("浏览器资料\(limit)。请在原环境中清理不需要的网站数据或扩展后重新导出。")
        }
    }

    struct ExportProgress: Equatable, Sendable {
        enum Stage: Equatable, Sendable {
            case preparingVM
            case quiescingBrowser
            case extractingState
            case resumingBrowser
            case stoppingTempVM
            case encrypting(completedBytes: UInt64, totalBytes: UInt64)
            case uploading(completedBytes: UInt64, totalBytes: UInt64)
        }

        var stage: Stage
        var isLinkExport: Bool = false

        var label: String {
            switch stage {
            case .preparingVM: return "正在准备环境…"
            case .quiescingBrowser: return "正在暂停内置浏览器以保证数据一致性…"
            case .extractingState: return "正在读取 Claude 与浏览器登录态…"
            case .resumingBrowser: return "正在恢复内置浏览器…"
            case .stoppingTempVM: return "正在关闭临时离线环境…"
            case .encrypting(let done, let total):
                if total > 0 {
                    return String(format: "正在加密备份… %.1f / %.1f MB", Double(done) / 1_048_576, Double(total) / 1_048_576)
                }
                return "正在加密备份…"
            case .uploading(let done, let total):
                if total > 0 {
                    return "正在上传 \(BackupLinkError.formatMB(done)) / \(BackupLinkError.formatMB(total))"
                }
                return "正在上传…"
            }
        }

        var fraction: Double {
            let localFraction: Double
            switch stage {
            case .preparingVM: localFraction = 0.12
            case .quiescingBrowser: localFraction = 0.25
            case .extractingState: localFraction = 0.45
            case .resumingBrowser: localFraction = 0.60
            case .stoppingTempVM: localFraction = 0.68
            case .encrypting(let done, let total):
                if total > 0 {
                    localFraction = 0.70 + 0.30 * min(1, Double(done) / Double(total))
                } else {
                    localFraction = 0.85
                }
            case .uploading(let done, let total):
                // P1-9: Uploading occupies 50%..100% monotonically.
                guard total > 0 else { return 0.50 }
                return 0.50 + 0.50 * min(1, Double(done) / Double(total))
            }
            // P1-9: Packing + encrypting occupies 0%..50% for link export.
            return isLinkExport ? (localFraction * 0.50) : localFraction
        }
    }

    struct RestoreProgress: Equatable, Sendable {
        enum Stage: Equatable, Sendable {
            case decrypting(completedBytes: UInt64, totalBytes: UInt64)
            case creatingAccount
            case bootingOffline
            case installingState
            case stoppingTempVM
        }

        var stage: Stage

        var label: String {
            switch stage {
            case .decrypting(let done, let total):
                if total > 0 {
                    return String(format: "正在解密并校验备份… %.1f / %.1f MB", Double(done) / 1_048_576, Double(total) / 1_048_576)
                }
                return "正在解密并校验备份…"
            case .creatingAccount: return "正在创建隔离环境磁盘…"
            case .bootingOffline: return "正在离线启动新环境…"
            case .installingState: return "正在写入登录态并校验完整性…"
            case .stoppingTempVM: return "正在关闭临时离线环境…"
            }
        }

        var fraction: Double {
            switch stage {
            case .decrypting(let done, let total):
                guard total > 0 else { return 0.25 }
                return 0.05 + 0.25 * min(1, Double(done) / Double(total))
            case .creatingAccount: return 0.40
            case .bootingOffline: return 0.60
            case .installingState: return 0.80
            case .stoppingTempVM: return 0.94
            }
        }
    }

    struct RestoreOptions: Equatable, Sendable {
        var displayName: String
        var targetID: AccountID
        var allowHostDirect: Bool
        var restoreBrowserState: Bool
    }

    enum ExportCleanupStep: String, Error {
        case pauseBrowser = "暂停内置浏览器"
        case detachShare = "卸载备份共享目录"
        case resumeBrowser = "恢复内置浏览器"
        case releaseDesktop = "解除桌面应用冻结"
    }

    /// Retained in memory for diagnostics only. A guest reply is not safe UI or log text.
    struct PauseFailure: Error, Equatable, CustomStringConvertible {
        let typeName: String
        let message: String
        let channel: GuestChannelError?
        // Only the payload-free channel kind or a fixed local category may leave memory.
        let description: String

        init(_ error: Error) {
            typeName = String(reflecting: type(of: error))
            message = String(describing: error)
            channel = error as? GuestChannelError
            description = channel.map { String(describing: $0.kind) } ?? (error is CancellationError ? "cancelled" : "unknown")
        }
    }

    enum BackupError: Error, LocalizedError, Equatable, CustomStringConvertible {
        case passphraseTooShort
        case busy(String)
        case staleGuestService
        case desktopNotQuiescent
        case leaseInvalidated
        case browserPauseRefused(GuestChannelError)
        case exportCleanupFailed(step: ExportCleanupStep, stopped: Bool, pause: PauseFailure? = nil)
        case exportStopUnconfirmed
        case chromiumDowngrade(sourceMajor: Int, targetMajor: Int)
        case invalidAccountID
        case duplicateAccountID(AccountID)
        case corruptSecret(String)
        case guestFailed(String)
        /// The account directory (with `.restore-pending`) already exists; retrying would duplicate it.
        case createdButGuestRestoreIncomplete(accountID: AccountID, displayName: String, cancelled: Bool, reason: String)

        var description: String {
            switch self {
            case .passphraseTooShort:
                return "备份密码至少需要 \(BackupContainer.minPassphraseLength) 个字符"
            case .busy(let reason):
                return reason
            case .staleGuestService:
                return "环境内的服务版本已过期，请先重启该环境后再导出备份。"
            case .desktopNotQuiescent:
                return "无法确认桌面应用已退出并暂停启动。请先退出桌面应用，或关机后导出备份。"
            case .leaseInvalidated:
                return "内置浏览器暂停已超时或环境中途重启，导出已中止，未生成备份文件。"
            case .browserPauseRefused:
                return "浏览器未能正常退出，已中止导出。请先保存网页、完成下载并关闭其他浏览器进程。若仍无法导出，请关闭并重新打开内置浏览器后重试。"
            case .exportCleanupFailed(let step, let stopped, _):
                if step == .pauseBrowser && stopped {
                    return "导出已中止，环境已关机。未能确认浏览器已暂停，请重试导出。"
                }
                let outcome = stopped ? "环境已关机。" : "未能确认环境已关机，环境操作仍被锁定。"
                return "无法确认已完成\(step.rawValue)，导出已中止。\(outcome)"
            case .exportStopUnconfirmed:
                return "未能确认临时环境已关机，导出已中止，环境操作仍被锁定。"
            case .chromiumDowngrade(let sourceMajor, let targetMajor):
                return "当前浏览器版本（Chromium \(targetMajor)）低于备份来源（\(sourceMajor)），请在浏览器版本不低于来源的 cchouse 上恢复。"
            case .invalidAccountID:
                return "环境 ID 格式无效，只能包含小写字母、数字和连字符。"
            case .duplicateAccountID(let id):
                return "环境 ID「\(id.rawValue)」已被占用，请修改后重试。"
            case .corruptSecret(let reason):
                return "读取或解析网络凭据失败：\(reason)"
            case .guestFailed(let reason):
                return reason
            case .createdButGuestRestoreIncomplete(_, let name, let cancelled, let reason):
                let tail = "请从备份另建一个环境，核对资料无误后，再决定是否删除这个未完成的环境。"
                if cancelled {
                    return "环境「\(name)」已创建，但登录态恢复已取消。\(tail)"
                }
                return "环境「\(name)」已创建，但登录态恢复未完成：\(reason)\n\(tail)"
            }
        }

        var errorDescription: String? { description }
    }

    enum RestoreFailureDisposition: Equatable {
        /// No account was created; the sheet may go back to the preview and retry. nil = cancelled.
        case retry(message: String?)
        /// The account exists; the sheet must not offer another restore from the same backup.
        case accountCreated(AccountID, message: String)
    }

    static func restoreFailureDisposition(for error: Error) -> RestoreFailureDisposition {
        if case .createdButGuestRestoreIncomplete(let id, _, _, _)? = error as? BackupError {
            return .accountCreated(id, message: "\(error)")
        }
        if error is CancellationError { return .retry(message: nil) }
        let presented = UserErrorFormatter.present(error)
        // No environment exists yet. What is left without a reason failed while writing the new one.
        return .retry(message: presented.summary == UserErrorFormatter.fallbackSummary
            ? "未能创建新环境。请检查 Mac 的磁盘空间和存放环境的磁盘是否可写，再重试。" : presented.userMessage)
    }

    static func expectedGuestBuild(bundle: Bundle = .main) -> String? {
        guard let commit = bundle.object(forInfoDictionaryKey: "CCHGuestdCommit") as? String else {
            return nil
        }
        let trimmed = commit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "dev" else { return nil }
        return trimmed
    }

    @MainActor
    static func duplicateExitIP(_ ip: String, in runtimes: [AccountRuntime], excluding id: AccountID? = nil) -> AccountRuntime? {
        runtimes.first { $0.id != id && $0.config.lastProbe?.ip == ip }
    }

    static func resolveRestoreNetwork(manifest: BackupManifest, allowHostDirect: Bool) -> NetworkMode {
        if manifest.account.network == .fixedNode || manifest.account.fixedNodeLocked {
            return .fixedNode
        }
        if manifest.account.network == .hostDirect {
            return allowHostDirect ? .hostDirect : .offline
        }
        return .offline
    }

    static func suggestedRestoreID(from suggestedID: AccountID, taken: Set<String>) -> AccountID {
        if !taken.contains(suggestedID.rawValue) { return suggestedID }
        for n in 2...999 {
            let suffix = "-\(n)"
            var head = String(suggestedID.rawValue.prefix(32 - suffix.count))
            while head.hasSuffix("-") { head.removeLast() }
            if let id = AccountID(head + suffix), !taken.contains(id.rawValue) { return id }
        }
        return AccountID.fallback(taken: taken)
    }

    static func suggestedDisplayName(from base: String, existing: [String]) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? "恢复的环境" : trimmed
        let conflict = { (s: String) in existing.contains { $0.caseInsensitiveCompare(s) == .orderedSame } }
        if !conflict(candidate) { return String(candidate.prefix(40)) }
        let suffix = "（恢复）"
        let first = String(candidate.prefix(40 - suffix.count)) + suffix
        if !conflict(first) { return first }
        for n in 2...99 {
            let numberedSuffix = "（恢复 \(n)）"
            let next = String(candidate.prefix(40 - numberedSuffix.count)) + numberedSuffix
            if !conflict(next) { return next }
        }
        return first
    }

    /// Clamps backup manifest CPU/memory settings to the target Mac's Virtualization.framework
    /// bounds so cross-machine restores onto a smaller Mac never create an unbootable account,
    /// while preserving valid in-bounds values.
    static func resolveRestoreResources(
        cpus: Int,
        memoryMiB: Int,
        limits: VMResourcePlan.FrameworkLimits = .current
    ) -> (cpus: Int, memoryMiB: Int) {
        let minCPU = max(1, limits.minCPUCount)
        let maxCPU = max(minCPU, limits.maxCPUCount)
        let minMiB64 = (limits.minMemoryBytes + (1024 * 1024 - 1)) / (1024 * 1024)
        let maxMiB64 = limits.maxMemoryBytes / (1024 * 1024)
        let minMiB = Int(min(max(1, minMiB64), UInt64(Int.max)))
        let maxMiB = Int(min(max(UInt64(minMiB), maxMiB64), UInt64(Int.max)))

        let resolvedCPUs: Int
        if (minCPU...maxCPU).contains(cpus) {
            resolvedCPUs = cpus
        } else if cpus <= 0 {
            resolvedCPUs = min(max(VMResourcePlan.standardCPUs, minCPU), maxCPU)
        } else {
            resolvedCPUs = min(max(cpus, minCPU), maxCPU)
        }

        let resolvedMemoryMiB: Int
        if (minMiB...maxMiB).contains(memoryMiB) {
            resolvedMemoryMiB = memoryMiB
        } else if memoryMiB <= 0 {
            resolvedMemoryMiB = min(max(VMResourcePlan.standardMemoryMiB, minMiB), maxMiB)
        } else {
            resolvedMemoryMiB = min(max(memoryMiB, minMiB), maxMiB)
        }

        return (resolvedCPUs, resolvedMemoryMiB)
    }
}

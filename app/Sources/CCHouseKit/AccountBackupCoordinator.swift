import CCHCore
import Darwin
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
    private static let guestCommandTimeoutSecs = 600
    // Leave time for transfer setup and lease release on either side of execGuest.
    private static let chromiumPauseTTLSecs = guestCommandTimeoutSecs + 60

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

    struct InspectedBackup: Sendable {
        let manifest: BackupManifest
        let createdAt: Date
        let secret: ProxySecret?
        let stagingDir: URL
        let claudeArchiveURL: URL?
        let browserArchiveURL: URL?

        var sourceAppVersion: String { manifest.source.appVersion }
        var hasProxySecret: Bool { fixedNodeSecret != nil }

        var endpointPreview: String? {
            guard let fixedNodeSecret, let node = try? NodeURI.parseStored(fixedNodeSecret.exit).get() else { return nil }
            // Decoded hosts (such as VMess's JSON address) may contain arbitrary text.
            var ipv6 = in6_addr()
            guard node.host.range(of: #"\A[\p{L}\p{M}\p{N}._-]+\z"#, options: .regularExpression) != nil ||
                  (!node.host.utf8.contains(0) && !node.host.utf8.contains(UInt8(ascii: "%")) &&
                   inet_pton(AF_INET6, node.host, &ipv6) == 1) else { return nil }
            return node.preview
        }

        fileprivate var fixedNodeSecret: ProxySecret? {
            AccountBackupCoordinator.resolveRestoreNetwork(manifest: manifest, allowHostDirect: false) == .fixedNode
                ? secret : nil
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: stagingDir)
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

    enum BackupError: Error, LocalizedError, Equatable, CustomStringConvertible {
        case passphraseTooShort
        case busy(String)
        case staleGuestService
        case desktopNotQuiescent
        case leaseInvalidated
        case exportCleanupFailed(step: ExportCleanupStep, stopped: Bool)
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
            case .exportCleanupFailed(let step, let stopped):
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
                let tail = "可前往该环境查看；如需完整登录态，请删除该环境后重新从备份恢复。"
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
        return .retry(message: "\(error)")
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
    static func exportAccountToLink(
        host: any BackupAccountHost,
        store: AccountStore,
        passphrase rawPassphrase: String,
        includeProxySecret: Bool,
        client: BackupLinkClient = BackupLinkClient(),
        appVersion: String? = nil,
        expectedGuestBuild: String? = expectedGuestBuild(),
        onProgress: @escaping @MainActor (ExportProgress) -> Void = { _ in }
    ) async throws -> BackupLinkReceipt {
        // P1-4: Use host-private upload staging dir (`run/backup-link-up-<uuid>/`), never mounted into guest VMs.
        let uploadDir = try store.prepareBackupLinkUploadDir(opID: UUID())
        defer { try? FileManager.default.removeItem(at: uploadDir) }
        let archiveURL = uploadDir.appendingPathComponent("archive.cchbackup")

        try await exportAccount(
            host: host,
            store: store,
            passphrase: rawPassphrase,
            includeProxySecret: includeProxySecret,
            destinationURL: archiveURL,
            appVersion: appVersion,
            expectedGuestBuild: expectedGuestBuild,
            onProgress: { progress in
                onProgress(.init(stage: progress.stage, isLinkExport: true))
            }
        )

        onProgress(.init(stage: .uploading(completedBytes: 0, totalBytes: 0), isLinkExport: true))
        return try await client.uploadAndActivate(
            fileURL: archiveURL,
            accountID: host.id,
            accountMachineIDB64: host.config.machineIdB64,
            store: store,
            onProgress: { done, total in
                Task { @MainActor in
                    onProgress(.init(stage: .uploading(completedBytes: done, totalBytes: total), isLinkExport: true))
                }
            }
        )
    }

    @MainActor
    static func exportAccount(
        host: any BackupAccountHost,
        store: AccountStore,
        passphrase rawPassphrase: String,
        includeProxySecret: Bool,
        destinationURL: URL,
        appVersion: String? = nil,
        expectedGuestBuild: String? = expectedGuestBuild(),
        onProgress: @escaping @MainActor (ExportProgress) -> Void = { _ in }
    ) async throws {
        let passphrase = BackupContainer.normalizePassphrase(rawPassphrase)
        guard passphrase.count >= BackupContainer.minPassphraseLength else {
            throw BackupError.passphraseTooShort
        }
        guard let permit = host.beginOperation(.exportBackup) else {
            throw BackupError.busy(host.lifecycleRefusal ?? "环境正在执行其他操作，暂无法导出备份")
        }

        let work = Task { @MainActor in
            let wasStopped = host.vmState == .stopped
            let opID = permit.id
            var stagingDir: URL?
            var activeLeaseToken: String?
            var bootStarted = false
            var shareAttached = false
            var desktopFreezeRequested = false
            var stopConfirmed = true
            let sealedURL = destinationURL.deletingLastPathComponent()
                .appendingPathComponent(".cch-backup-\(opID.uuidString).tmp")

            defer {
                if let dir = stagingDir {
                    try? FileManager.default.removeItem(at: dir)
                }
                try? FileManager.default.removeItem(at: sealedURL)
                // The runtime keeps the permit until VZ confirms the stop, then settles it once.
                host.finishOperation(permit)
            }

            @MainActor func detachTransferShare() async throws {
                guard shareAttached else { return }
                do { try await host.attachTransferShare(nil, readOnly: false) }
                catch { throw ExportCleanupStep.detachShare }
                shareAttached = false
            }

            @MainActor func resumeBrowser() async throws {
                guard let token = activeLeaseToken else { return }
                do { try await host.chromiumResume(leaseToken: token) }
                catch { throw ExportCleanupStep.resumeBrowser }
                activeLeaseToken = nil
            }

            @MainActor func releaseDesktopFreeze() async throws {
                guard desktopFreezeRequested else { return }
                do { try await host.releaseDesktopForExport(owner: permit) }
                catch { throw ExportCleanupStep.releaseDesktop }
                desktopFreezeRequested = false
            }

            @MainActor func stopVM() async {
                await host.stopForBackup(owner: permit)
                stopConfirmed = host.vmState == .stopped
                bootStarted = false
            }

            do {
                try Task.checkCancellation()

                let configSnapshot = host.config
                let exportedSecret: ProxySecret?
                if includeProxySecret,
                   configSnapshot.network == .fixedNode,
                   configSnapshot.proxy?.isPendingBinding != true {
                    guard let loaded = try store.secrets.load(host.id) else {
                        throw BackupError.corruptSecret("未找到当前环境的网络凭据，无法连同网络导出")
                    }
                    exportedSecret = loaded
                } else {
                    exportedSecret = nil
                }

                let createdStaging = try store.prepareBackupStaging(prefix: "export", opID: opID)
                stagingDir = createdStaging

                if wasStopped {
                    onProgress(.init(stage: .preparingVM))
                    bootStarted = true
                    try await withTaskCancellationHandler {
                        try await host.ensureRunningForBackup(
                            owner: permit,
                            bootNetworkOverride: .offline,
                            bootText: "正在离线启动以导出备份…"
                        )
                    } onCancel: {
                        Task { @MainActor in
                            await host.stopForBackup(owner: permit)
                        }
                    }
                } else {
                    onProgress(.init(stage: .preparingVM))
                    try await host.ensureRunningForBackup(owner: permit, bootNetworkOverride: nil, bootText: nil)
                }

                try Task.checkCancellation()

                if let expectedGuestBuild {
                    let actualBuild = try await host.ensureGuestBuild()
                    let knownLegacy = !wasStopped && AccountDesktopApps.knownLegacyGuestBuilds.contains(actualBuild ?? "")
                    guard actualBuild == expectedGuestBuild || knownLegacy else {
                        throw BackupError.staleGuestService
                    }
                }

                if !wasStopped {
                    desktopFreezeRequested = true
                    try await host.freezeDesktopForExport(owner: permit)
                }

                onProgress(.init(stage: .quiescingBrowser))
                let lease: ChromiumPauseLease
                do { lease = try await host.chromiumPause(ttlSecs: chromiumPauseTTLSecs) }
                catch { throw ExportCleanupStep.pauseBrowser } // The guest may have paused without returning a lease.
                activeLeaseToken = lease.token

                try Task.checkCancellation()

                if !wasStopped {
                    try await host.provePluginsQuiescentForExport(owner: permit)
                    try await host.revalidateDesktopForExport(owner: permit)
                }
                try Task.checkCancellation()
                onProgress(.init(stage: .extractingState))
                shareAttached = true
                try await host.attachTransferShare(createdStaging, readOnly: false)

                let exitCode = try await host.execGuest(
                    LogicalStateScripts.backup(dir: guestTransferDir, includeBrowser: true),
                    timeout: TimeInterval(guestCommandTimeoutSecs)
                )
                if !wasStopped { try await host.revalidateDesktopForExport(owner: permit) }
                try Task.checkCancellation()
                try await detachTransferShare()

                switch exitCode {
                case 0, LogicalStateScripts.nothingToKeep:
                    break
                case LogicalStateScripts.unsafeSource:
                    throw BackupError.guestFailed("检测到登录态路径包含符号链接或异常文件类型，已拒绝导出。")
                case LogicalStateScripts.verifyFailed:
                    throw BackupError.guestFailed("登录态一致性校验失败，请重试导出。")
                case LogicalStateScripts.unportableKeyring:
                    throw BackupError.guestFailed("浏览器凭证使用了不可迁移的系统密钥环加密，无法跨机恢复。")
                default:
                    throw BackupError.guestFailed("导出登录状态失败（退出码 \(exitCode)）。")
                }

                try Task.checkCancellation()

                onProgress(.init(stage: .resumingBrowser))
                try await resumeBrowser()

                if bootStarted {
                    onProgress(.init(stage: .stoppingTempVM))
                    await stopVM()
                    guard stopConfirmed else { throw BackupError.exportStopUnconfirmed }
                }

                let manifest = BackupManifest(
                    source: .init(
                        appVersion: appVersion ?? MaintenanceCenter.appVersion,
                        chromiumVersion: lease.chromiumVersion,
                        chromiumMajor: lease.chromiumMajor
                    ),
                    account: .init(
                        suggestedID: configSnapshot.id,
                        displayName: configSnapshot.displayName,
                        cpus: configSnapshot.cpus,
                        memoryMiB: configSnapshot.memoryMiB,
                        network: configSnapshot.network,
                        fixedNodeLocked: store.isFixedNodeLocked(host.id) || configSnapshot.network == .fixedNode,
                        clipboardSync: configSnapshot.clipboardSync,
                        samePath: configSnapshot.samePath,
                        sharedFolderNames: configSnapshot.sharedFolders.map(\.shareName)
                    ),
                    // seal derives presence and digests from the actual inputs.
                    contents: .init(hasProxySecret: exportedSecret != nil, hasClaudeState: false, hasBrowserState: false)
                )

                try Task.checkCancellation()

                let progressHandler = onProgress
                let sealTask = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    let (claude, browser) = try verifiedArchives(in: createdStaging, exitCode: exitCode)
                    try BackupContainer.seal(
                        manifest: manifest,
                        secret: exportedSecret,
                        claudeArchiveURL: claude?.url,
                        browserArchiveURL: browser?.url,
                        passphrase: passphrase,
                        to: sealedURL,
                        expectedClaude: claude?.integrity,
                        expectedBrowser: browser?.integrity,
                        isCancelled: { Task.isCancelled },
                        onProgress: { done, total in
                            Task { @MainActor in
                                progressHandler(.init(stage: .encrypting(completedBytes: done, totalBytes: total)))
                            }
                        }
                    )
                }
                try await withTaskCancellationHandler {
                    do { try await sealTask.value }
                    catch BackupContainer.Error.digestMismatch { throw invalidArchive }
                } onCancel: {
                    sealTask.cancel()
                }
                if !wasStopped { try await host.revalidateDesktopForExport(owner: permit) }
                try Task.checkCancellation()
                try await releaseDesktopFreeze()
                try Task.checkCancellation()
                guard rename(sealedURL.path, destinationURL.path) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            } catch {
                do {
                    // Once a guest acknowledgement is missing, keep admission closed and stop.
                    if let failedStep = error as? ExportCleanupStep { throw failedStep }
                    // Share settlement observes cancellation. Cleanup must be able to await its proof
                    // even after the export task has been cancelled.
                    try await Task { @MainActor in
                        try await detachTransferShare()
                        try await resumeBrowser()
                        try await releaseDesktopFreeze()
                    }.value
                } catch let failedStep as ExportCleanupStep {
                    await stopVM()
                    throw BackupError.exportCleanupFailed(step: failedStep, stopped: stopConfirmed)
                }
                if bootStarted {
                    await stopVM()
                    guard stopConfirmed else { throw BackupError.exportStopUnconfirmed }
                }
                throw error
            }
        }
        host.registerOperationCancel { work.cancel() }
        try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    @MainActor
    static func inspectBackup(
        archiveURL: URL,
        passphrase rawPassphrase: String,
        store: AccountStore,
        onProgress: @escaping @MainActor (RestoreProgress) -> Void = { _ in }
    ) async throws -> InspectedBackup {
        let staging = try store.prepareBackupStaging(prefix: "restore", opID: UUID())
        let openTask = Task.detached(priority: .userInitiated) {
            try BackupContainer.open(
                at: archiveURL,
                passphrase: rawPassphrase,
                stagingDirectory: staging,
                isCancelled: { Task.isCancelled },
                onProgress: { done, total in
                    Task { @MainActor in
                        onProgress(.init(stage: .decrypting(completedBytes: done, totalBytes: total)))
                    }
                }
            )
        }
        do {
            let opened = try await withTaskCancellationHandler {
                try await openTask.value
            } onCancel: {
                openTask.cancel()
            }
            try Task.checkCancellation()
            return InspectedBackup(
                manifest: opened.manifest,
                createdAt: opened.createdAt,
                secret: opened.secret,
                stagingDir: staging,
                claudeArchiveURL: opened.claudeArchiveURL,
                browserArchiveURL: opened.browserArchiveURL
            )
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// Returns nil when the backup carries no fixed-node credential.
    static func probeRestoreNode(inspected: InspectedBackup, store: AccountStore) async throws -> AccountConfig.Probe? {
        guard let secret = inspected.fixedNodeSecret else { return nil }
        _ = try parseBackupNode(secret.exit)
        if let front = secret.front, !front.isEmpty {
            _ = try parseBackupNode(front)
        }
        let result = try await NodeProbeRunner(pidfileOwner: "restore-probe").run(secret: secret, runDir: store.paths.runDir)
        return AccountConfig.Probe(ip: result.ip, location: result.location, isp: result.isp,
                                   latencyMs: result.latencyMs, checkedAt: Date(), timezone: result.timezone)
    }

    @MainActor
    static func duplicateExitIP(_ ip: String, in runtimes: [AccountRuntime], excluding id: AccountID? = nil) -> AccountRuntime? {
        runtimes.first { $0.id != id && $0.config.lastProbe?.ip == ip }
    }

    private static func parseBackupNode(_ uri: String) throws -> NodeSpec {
        guard let node = try? NodeURI.parseStored(uri).get() else {
            throw BackupError.corruptSecret("网络链接格式无效")
        }
        if let unsupported = node.unsupportedReason {
            throw BackupError.corruptSecret(unsupported)
        }
        return node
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

    @MainActor
    static func restoreAccount(
        inspected: InspectedBackup,
        options: RestoreOptions,
        store: AccountStore,
        skipBackupNode: Bool = false,
        probe: AccountConfig.Probe? = nil,
        targetBaseChromiumMajor: Int? = nil,
        expectedGuestBuild: String? = expectedGuestBuild(),
        linkIDsToCleanOnSuccess: Set<String> = [],
        resourceLimits: VMResourcePlan.FrameworkLimits = .current,
        makeRuntime: @escaping @MainActor (AccountConfig) -> any BackupAccountHost,
        onProgress: @escaping @MainActor (RestoreProgress) -> Void = { _ in }
    ) async throws -> AccountConfig {
        let displayName = try store.validateNewDisplayName(options.displayName)
        guard AccountID(options.targetID.rawValue) != nil else {
            throw BackupError.invalidAccountID
        }
        guard !store.takenAccountIDs.contains(options.targetID.rawValue) else {
            throw BackupError.duplicateAccountID(options.targetID)
        }

        let targetNetwork = resolveRestoreNetwork(manifest: inspected.manifest, allowHostDirect: options.allowHostDirect)
        let restoreBrowser = options.restoreBrowserState && inspected.browserArchiveURL != nil
        let restoreClaude = inspected.claudeArchiveURL != nil

        if restoreBrowser,
           let srcMajor = inspected.manifest.source.chromiumMajor,
           let baseMajor = targetBaseChromiumMajor,
           baseMajor < srcMajor {
            throw BackupError.chromiumDowngrade(sourceMajor: srcMajor, targetMajor: baseMajor)
        }

        let parsedNode: NodeSpec?
        let restoredSecret: ProxySecret?
        if !skipBackupNode, let secret = inspected.fixedNodeSecret {
            parsedNode = try parseBackupNode(secret.exit)
            restoredSecret = secret
        } else {
            parsedNode = nil
            restoredSecret = nil
        }

        let needsGuestRestore = restoreClaude || restoreBrowser
        let resolvedResources = resolveRestoreResources(
            cpus: inspected.manifest.account.cpus,
            memoryMiB: inspected.manifest.account.memoryMiB,
            limits: resourceLimits
        )

        try Task.checkCancellation()
        onProgress(.init(stage: .creatingAccount))
        let createTask = Task.detached(priority: .userInitiated) {
            // Last exit before the account directory is committed to disk.
            try Task.checkCancellation()
            return try store.create(
                id: options.targetID,
                displayName: displayName,
                network: targetNetwork,
                node: parsedNode,
                secret: restoredSecret,
                probe: restoredSecret == nil ? nil : probe,
                cpus: resolvedResources.cpus,
                memoryMiB: resolvedResources.memoryMiB,
                clipboardSync: inspected.manifest.account.clipboardSync,
                samePath: inspected.manifest.account.samePath,
                allowPendingFixedNode: targetNetwork == .fixedNode && restoredSecret == nil,
                markRestorePending: needsGuestRestore,
                restoredFolderNames: inspected.manifest.account.sharedFolderNames
            )
        }
        let config = try await withTaskCancellationHandler {
            try await createTask.value
        } onCancel: {
            createTask.cancel()
        }

        let host = makeRuntime(config)
        guard needsGuestRestore else {
            inspected.cleanup()
            BackupLinkDownloadStore(paths: store.paths).removeCompleteCopies(for: linkIDsToCleanOnSuccess)
            return config
        }

        // From here on the account exists; every failure must say so instead of inviting a retry.
        do {
            return try await restoreGuestState(
                host: host, config: config, inspected: inspected, store: store,
                restoreBrowser: restoreBrowser, expectedGuestBuild: expectedGuestBuild,
                linkIDsToCleanOnSuccess: linkIDsToCleanOnSuccess, onProgress: onProgress
            )
        } catch {
            inspected.cleanup()
            throw BackupError.createdButGuestRestoreIncomplete(
                accountID: config.id,
                displayName: config.displayName,
                cancelled: error is CancellationError || Task.isCancelled,
                reason: guestRestoreFailureReason(error)
            )
        }
    }

    /// The preview is gone once the account exists, so reasons must not suggest options picked there.
    private static func guestRestoreFailureReason(_ error: Error) -> String {
        switch error as? BackupError {
        case .chromiumDowngrade(let sourceMajor, let targetMajor)?:
            return "环境的 Chromium 主版本（\(targetMajor)）低于备份来源版本（\(sourceMajor)），未导入登录态。"
        case .staleGuestService?:
            return "环境内的服务版本已过期，未导入登录态。"
        case .leaseInvalidated?:
            return "内置浏览器暂停已超时或环境中途重启，无法确认登录状态已完整写入。"
        default:
            return "\(error)"
        }
    }

    @MainActor
    private static func restoreGuestState(
        host: any BackupAccountHost,
        config: AccountConfig,
        inspected: InspectedBackup,
        store: AccountStore,
        restoreBrowser: Bool,
        expectedGuestBuild: String?,
        linkIDsToCleanOnSuccess: Set<String>,
        onProgress: @escaping @MainActor (RestoreProgress) -> Void
    ) async throws -> AccountConfig {
        guard let permit = host.beginOperation(.restore) else {
            throw BackupError.busy(host.lifecycleRefusal ?? "无法获取环境恢复操作权限")
        }

        let work = Task { @MainActor in
            var activeLeaseToken: String?
            var bootStarted = false
            var shareAttached = false

            @MainActor func cleanupGuestPhase() async {
                if shareAttached {
                    do { try await host.attachTransferShare(nil, readOnly: true) }
                    catch { bootStarted = true }
                    shareAttached = false
                }
                if let token = activeLeaseToken {
                    activeLeaseToken = nil
                    try? await host.chromiumResume(leaseToken: token)
                }
                if bootStarted {
                    onProgress(.init(stage: .stoppingTempVM))
                    await host.stopForBackup(owner: permit)
                    bootStarted = false
                }
                host.finishOperation(permit)
                host.refreshRestoreMarkers()
            }

            do {
                try Task.checkCancellation()

                onProgress(.init(stage: .bootingOffline))
                bootStarted = true
                try await withTaskCancellationHandler {
                    try await host.ensureRunningForBackup(
                        owner: permit,
                        bootNetworkOverride: .offline,
                        bootText: "正在离线启动以恢复登录态…"
                    )
                } onCancel: {
                    Task { @MainActor in
                        await host.stopForBackup(owner: permit)
                    }
                }

                try Task.checkCancellation()

                if let expectedGuestBuild {
                    let actualBuild = try await host.ensureGuestBuild()
                    guard actualBuild == expectedGuestBuild else {
                        throw BackupError.staleGuestService
                    }
                }

                let lease = try await host.chromiumPause(ttlSecs: chromiumPauseTTLSecs)
                activeLeaseToken = lease.token

                if restoreBrowser,
                   let srcMajor = inspected.manifest.source.chromiumMajor,
                   let dstMajor = lease.chromiumMajor,
                   dstMajor < srcMajor {
                    throw BackupError.chromiumDowngrade(sourceMajor: srcMajor, targetMajor: dstMajor)
                }

                try Task.checkCancellation()

                onProgress(.init(stage: .installingState))
                shareAttached = true
                try await host.attachTransferShare(inspected.stagingDir, readOnly: true)

                let exitCode = try await host.execGuest(
                    LogicalStateScripts.restore(dir: guestTransferDir, restoreBrowser: restoreBrowser),
                    timeout: TimeInterval(guestCommandTimeoutSecs)
                )
                try await host.attachTransferShare(nil, readOnly: true)
                shareAttached = false

                switch exitCode {
                case 0:
                    break
                case LogicalStateScripts.unsafeArchive:
                    throw BackupError.guestFailed("备份归档路径或文件类型校验未通过，已拒绝写入。")
                case LogicalStateScripts.archiveTooLarge:
                    throw BackupError.guestFailed("备份归档超出安全大小或文件数量上限。")
                case LogicalStateScripts.verifyFailed:
                    throw BackupError.guestFailed("恢复后登录态完整性校验失败。")
                default:
                    throw BackupError.guestFailed("恢复登录状态失败（退出码 \(exitCode)）。")
                }

                try Task.checkCancellation()

                let tokenToResume = lease.token
                activeLeaseToken = nil
                do {
                    try await host.chromiumResume(leaseToken: tokenToResume)
                } catch {
                    throw BackupError.leaseInvalidated
                }

                try Task.checkCancellation()
                try store.clearRestorePending(config.id)
                await cleanupGuestPhase()
                inspected.cleanup()
                BackupLinkDownloadStore(paths: store.paths).removeCompleteCopies(for: linkIDsToCleanOnSuccess)
                return config
            } catch {
                await cleanupGuestPhase()
                inspected.cleanup()
                throw Task.isCancelled ? CancellationError() : error
            }
        }
        host.registerOperationCancel { work.cancel() }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private static let invalidArchive = BackupError.guestFailed("无法确认登录态归档完整，已中止导出。请重试。")
    private typealias ExportArchive = (url: URL, integrity: BackupContainer.ArchiveIntegrity)

    /// Check the detached share against the guest records. The seal loop verifies the bytes.
    private static func verifiedArchives(in directory: URL, exitCode: Int32) throws -> (ExportArchive?, ExportArchive?) {
        let url = directory.appendingPathComponent(LogicalStateScripts.archiveManifestName)
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw invalidArchive }
        defer { close(fd) }
        var info = stat()
        // Two records, each at most 20 decimal digits, a space, 64 hex digits and LF.
        var bytes = [UInt8](repeating: 0, count: 2 * (20 + 1 + 64 + 1) + 1)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size < bytes.count,
              Darwin.read(fd, &bytes, bytes.count) == info.st_size,
              let text = String(bytes: bytes.prefix(Int(info.st_size)), encoding: .ascii)
        else { throw invalidArchive }
        let records = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard records.count == 3, records[2].isEmpty else { throw invalidArchive }

        func archive(_ name: String, record: Substring) throws -> ExportArchive? {
            let url = directory.appendingPathComponent(name)
            var st = stat()
            guard lstat(url.path, &st) == 0 else {
                if errno == ENOENT, record == "-" { return nil }
                throw invalidArchive
            }
            let fields = record.split(separator: " ", omittingEmptySubsequences: false)
            guard st.st_mode & S_IFMT == S_IFREG, st.st_size > 0,
                  fields.count == 2, fields[0] == String(st.st_size),
                  let integrity = BackupContainer.ArchiveIntegrity(size: UInt64(st.st_size), sha256: String(fields[1]))
            else { throw invalidArchive }
            return (url, integrity)
        }
        let claude = try archive(LogicalStateScripts.claudeArchiveName, record: records[0])
        let browser = try archive(LogicalStateScripts.browserArchiveName, record: records[1])
        let empty = claude == nil && browser == nil
        guard exitCode == (empty ? LogicalStateScripts.nothingToKeep : 0) else { throw invalidArchive }
        return (claude, browser)
    }
}

extension AccountRuntime: BackupAccountHost {
    func freezeDesktopForExport(owner: AccountTxn.Permit) async throws {
        do { try await desktopApps.freezeForBackup(owner) }
        catch is CancellationError { throw CancellationError() }
        catch { throw AccountBackupCoordinator.BackupError.desktopNotQuiescent }
    }

    func revalidateDesktopForExport(owner: AccountTxn.Permit) async throws {
        do { try await desktopApps.revalidateBackup(owner) }
        catch is CancellationError { throw CancellationError() }
        catch { throw AccountBackupCoordinator.BackupError.desktopNotQuiescent }
    }

    func releaseDesktopForExport(owner: AccountTxn.Permit) async throws {
        try await desktopApps.releaseBackup(owner)
    }
    func provePluginsQuiescentForExport(owner: AccountTxn.Permit) async throws {
        guard ownsPluginStopPermit(owner), owner.kind == .exportBackup, !pluginAdmissionClosed else {
            throw AccountBackupCoordinator.BackupError.guestFailed("无法暂停扩展")
        }
        // The guest host probe cannot succeed without the boot-pinned device. This is
        // independent of guestd's version or ability to inspect its cgroup.
        guard pluginDeviceAttached else { return }
        do { try await plugins.proveStopped(nil, owner: owner, timeout: .seconds(10)) }
        catch { throw AccountBackupCoordinator.BackupError.guestFailed("无法暂停扩展") }
    }

    func ensureRunningForBackup(owner: AccountTxn.Permit, bootNetworkOverride: NetworkMode?, bootText: String?) async throws {
        try Task.checkCancellation()
        let box = StartContinuationBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard box.install(continuation) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                start(bootText: bootText, owner: owner, bootNetworkOverride: bootNetworkOverride) { result in
                    box.resume(with: result)
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    func stopForBackup(owner: AccountTxn.Permit) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var resumed = false
            let finish = {
                guard !resumed else { return }
                resumed = true
                continuation.resume()
            }
            let accepted = stop(owner: owner, completion: finish)
            if !accepted {
                finish()
            }
        }
    }

    func chromiumPause(ttlSecs: Int) async throws -> ChromiumPauseLease {
        let body = try await guest.sendAsync(.chromiumPause(ttlSecs: ttlSecs), timeout: 30)
        guard let token = body["lease_token"]?.string, !token.isEmpty else {
            throw AccountBackupCoordinator.BackupError.guestFailed("未能确认浏览器已暂停。")
        }
        let version = body["chromium_version"]?.string
        let major = body["chromium_major"]?.double.flatMap { $0 > 0 ? Int($0) : nil }
            ?? version.flatMap(LogicalStateScripts.parseChromiumMajor)
        return ChromiumPauseLease(token: token, chromiumVersion: version, chromiumMajor: major)
    }

    func chromiumResume(leaseToken: String) async throws {
        _ = try await guest.sendAsync(.chromiumResume(leaseToken: leaseToken), timeout: 15)
    }

    func execGuest(_ cmd: [String], timeout: TimeInterval) async throws -> Int32 {
        guard let vm else {
            throw AccountBackupCoordinator.BackupError.guestFailed("环境未在运行，无法执行命令")
        }
        let code = try await GuestExec.run(vm, cmd: cmd, timeout: timeout)
        return Int32(code)
    }
}

import CCHCore
import Darwin
import Foundation

// Export pipeline: stop permit, desktop/plugin quiescence, Chromium pause, transfer share,
// guest extraction, sealing and the cleanup ordering that keeps admission closed on failure.

extension AccountBackupCoordinator {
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
            },
            // Deleted once uploaded, so there is no name to keep.
            syncFolder: { _ in }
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
        onProgress: @escaping @MainActor (ExportProgress) -> Void = { _ in },
        syncFolder: @escaping @Sendable (URL) throws -> Void = { try BackupContainer.syncFolder(of: $0) }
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
            var guestScriptPending = false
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
                try Task.checkCancellation()
                do {
                    if wasStopped {
                        lease = try await host.chromiumPause(ttlSecs: chromiumPauseTTLSecs)
                    } else {
                        // Cancelling a live export must not discard the bounded
                        // pause reply. Cleanup needs the lease or proof of rollback.
                        lease = try await Task { @MainActor in
                            try await host.chromiumPause(ttlSecs: chromiumPauseTTLSecs)
                        }.value
                    }
                } catch let error as GuestChannelError where error.kind == .remote && error.message == "chromium_export_refused" {
                    // guestd has rolled back and issued no lease. Normal cleanup
                    // thaws the desktop and stops only a temporary export boot.
                    try Task.checkCancellation()
                    NSLog("cchouse: export browser pause failed (refused)")
                    throw BackupError.browserPauseRefused(error)
                } catch {
                    // The guest may have paused without returning a lease.
                    // Keep the original failure through the mandatory stop.
                    let failure = PauseFailure(error)
                    NSLog("cchouse: export browser pause failed (%@)", failure.description)
                    throw failure
                }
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

                guestScriptPending = true
                let exitCode = try await runScript(
                    LogicalStateScripts.backup(dir: guestTransferDir, includeBrowser: true), on: host,
                    timeoutReason: "整理要备份的资料超过 \(guestCommandTimeoutSecs / 60) 分钟，已停止，没有生成备份。请先结束环境中正在运行的任务，或关闭环境后重新导出。仍然超时时，请精简资料后再导出。"
                )
                guestScriptPending = false
                if !wasStopped { try await host.revalidateDesktopForExport(owner: permit) }
                try Task.checkCancellation()
                try await detachTransferShare()

                if let error = scriptError(exitCode) { throw error }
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
                try await Task.detached { try syncFolder(destinationURL) }.value
            } catch {
                if let failure = error as? PauseFailure {
                    await stopVM()
                    throw BackupError.exportCleanupFailed(step: .pauseBrowser, stopped: stopConfirmed, pause: failure)
                }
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
                if guestScriptPending { await sweepGuestLeftovers(host) }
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

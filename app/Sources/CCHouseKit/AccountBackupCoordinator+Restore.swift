import CCHCore
import CCHGateway
import Darwin
import Foundation

// Restore pipeline: archive inspection, node probe, account creation with the restored credential,
// and the offline guest phase that installs logical state before clearing the restore marker.

extension AccountBackupCoordinator {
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

    private static func parseBackupNode(_ uri: String) throws -> NodeSpec {
        guard let node = try? NodeURI.parseStored(uri).get() else {
            throw BackupError.corruptSecret("网络链接格式无效")
        }
        if let unsupported = node.unsupportedReason {
            throw BackupError.corruptSecret(unsupported)
        }
        return node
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
        restoredCopy: BackupLinkDownloadStore.LocalCopy? = nil,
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

        // A link works once. If anything was left out, its copy may be the only way to get that back.
        let restoresEverything = restoreBrowser == (inspected.browserArchiveURL != nil)
            && (restoredSecret != nil) == (inspected.fixedNodeSecret != nil)
        let finishedCopy = restoresEverything ? restoredCopy : nil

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
            // Refuses, and keeps everything, when the directory is no longer exactly what was restored.
            // Cancelled while the environment was being created: it is complete, but the copy stays.
            if let finishedCopy, !Task.isCancelled { try? BackupLinkDownloadStore(paths: store.paths).remove(finishedCopy) }
            return config
        }

        // From here on the account exists; every failure must say so instead of inviting a retry.
        do {
            return try await restoreGuestState(
                host: host, config: config, inspected: inspected, store: store,
                restoreBrowser: restoreBrowser, expectedGuestBuild: expectedGuestBuild,
                finishedCopy: finishedCopy, onProgress: onProgress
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
            return leaseLostReason
        default:
            return guestFailureReason(error)
        }
    }

    private static let leaseLostReason = "内置浏览器暂停已超时或环境中途重启，无法确认登录状态已完整写入。"
    private static let connectionLostReason = "与环境的连接已断开，无法确认资料已完整写入。"
    private static let unknownGuestReason = "环境内出现未知错误，可通过「帮助 → 导出诊断包…」协助排查。"

    /// guestd answers in English. Known replies get a reason; the rest is never shown as is.
    private static func guestFailureReason(_ error: Error) -> String {
        switch error {
        case let channel as GuestChannelError:
            switch channel.kind {
            case .disconnected, .writeFailed, .notReady: return connectionLostReason
            case .timedOut: return "环境长时间没有响应，无法确认资料已完整写入。"
            case .interactionsPaused, .validationFailed, .encodeFailed, .payloadTooLarge: return unknownGuestReason
            case .remote: break
            }
            switch channel.message {
            case "browser_already_paused", "browser busy":
                return "内置浏览器正被另一项操作占用，未导入登录态。"
            case "chromium processes did not exit", "chromium quit timed out":
                return "内置浏览器没有正常退出，未导入登录态。"
            case "chromium respawned during quiesce":
                return "内置浏览器退出后又重新启动，未导入登录态。"
            case "lease_expired_or_invalid": return leaseLostReason
            default: return unknownGuestReason
            }
        case let exec as GuestExec.ExecError where exec.isConnectionLoss: return connectionLostReason
        case is FrameError: return "无法识别环境返回的数据，无法确认资料已完整写入。"
        case is Gateway.Failure: return "环境的网络组件出错，未导入登录态。"
        default:
            let presented = UserErrorFormatter.present(error)
            return presented.summary == UserErrorFormatter.fallbackSummary ? unknownGuestReason : presented.userMessage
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
        finishedCopy: BackupLinkDownloadStore.LocalCopy?,
        onProgress: @escaping @MainActor (RestoreProgress) -> Void
    ) async throws -> AccountConfig {
        guard let permit = host.beginOperation(.restore) else {
            throw BackupError.busy(host.lifecycleRefusal ?? "无法获取环境恢复操作权限")
        }

        let work = Task { @MainActor in
            var activeLeaseToken: String?
            var bootStarted = false
            var shareAttached = false
            var guestScriptPending = false

            @MainActor func cleanupGuestPhase() async {
                if shareAttached {
                    do { try await host.attachTransferShare(nil, readOnly: true) }
                    catch { bootStarted = true }
                    shareAttached = false
                }
                // Before the browser resumes: the sweep may have to put its previous profile back.
                if guestScriptPending { await sweepGuestLeftovers(host) }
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

                guestScriptPending = true
                let exitCode = try await runScript(
                    LogicalStateScripts.restore(
                        dir: guestTransferDir, restoreBrowser: restoreBrowser,
                        requireClaude: inspected.claudeArchiveURL != nil, requireBrowser: restoreBrowser), on: host,
                    timeoutReason: "写入资料超过 \(guestCommandTimeoutSecs / 60) 分钟，已停止。请先关闭其他正在运行的环境，再用同一份备份重试。"
                )
                guestScriptPending = false
                do {
                    try await host.attachTransferShare(nil, readOnly: true)
                    shareAttached = false
                } catch {
                    // Why the script failed matters more. The cleanup detaches again or stops the VM.
                    guard exitCode != 0 else { throw error }
                    NSLog("cchouse: restore share detach failed after script exit %d", exitCode)
                }

                if let error = scriptError(exitCode) { throw error }
                switch exitCode {
                case 0:
                    break
                case LogicalStateScripts.unsafeArchive:
                    throw BackupError.guestFailed("备份中有不允许的文件路径或类型，已拒绝写入。请换一份备份，或在原环境重新导出。")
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
                } catch let error as GuestChannelError where error.kind != .remote {
                    throw error // Not an expired pause: the environment stopped answering.
                } catch {
                    throw BackupError.leaseInvalidated
                }

                try Task.checkCancellation()
                try store.clearRestorePending(config.id)
                await cleanupGuestPhase()
                inspected.cleanup()
                // Cancelled while the environment was shutting down: it is complete, but the copy stays.
                if let finishedCopy, !Task.isCancelled { try? BackupLinkDownloadStore(paths: store.paths).remove(finishedCopy) }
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
}

import CCHCore
import Foundation

// Backup host adapter: the runtime side of export and restore (desktop freeze, plugin stop proof,
// permit-owned boot and stop, Chromium lease and guest exec).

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
        let forExport = operation?.kind == .exportBackup
        if forExport, activeBootNetworkOverride == .offline, let vm = readyVM {
            // On a temporary boot guestd can answer before the wrapper consumes
            // the last session. Pausing then can catch Chromium mid-restore.
            // Keep a headless guest exportable if the desktop never appears.
            let owner = operation
            let deadline = ContinuousClock.now + .seconds(8)
            while !guiReady && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
                guard acceptsReadyVM(vm), operation == owner else { throw CancellationError() }
            }
        }
        let request = GuestProtocol.Request.chromiumPause(ttlSecs: ttlSecs, forExport: forExport)
        let body = try await guest.sendAsync(request, timeout: 30)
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

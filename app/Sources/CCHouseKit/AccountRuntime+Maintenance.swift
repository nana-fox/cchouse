import CCHCore
import Foundation
import os

// Offline maintenance: system component upgrades, desktop maintenance boots and disk reset. Each
// runs under one operation permit and leaves the disk claimed while its VM has not confirmed a stop.

extension AccountRuntime {
    enum SystemUpgradeSkip: Equatable, Sendable {
        case modified
        case failed
    }

    enum UpgradeRetryLock: Equatable {
        /// Category 2 (`Outcome.guestSpace` / exit 73): allow one ordinary boot to free guest
        /// disk space, then clear once that ordinary VM stops.
        case skipNextOrdinaryBoot(target: String, ordinaryBootActive: Bool)
        /// Category 3 (`Outcome.modified` or deterministic failure): locked for this app run.
        case lockedForSession(target: String)
    }

    /// True when this account's system components can be upgraded automatically (ignoring any session skip).
    var isUpgradeEligibleIgnoringSkip: Bool {
        guard let manifest = upgradeManifest(),
              config.needsSystemUpgrade(to: manifest.diskID),
              !restorePending else { return false }
        return AccountUpgrade.supports(manifest)
    }

    /// True when this account's system components can be upgraded automatically on start/restart.
    var canAutoUpgradeSystem: Bool {
        systemUpgradeSkip == nil && isUpgradeEligibleIgnoringSkip
    }

    func clearUpgradeSkipForRetry() {
        systemUpgradeSkip = nil
        upgradeRetryLock = nil
        upgradeModifiedPaths = []
    }

    /// Exact 1-based path list forwarded from `AccountUpgrade.managedUpgradePaths`.
    nonisolated static var managedUpgradePaths: [String] { AccountUpgrade.managedUpgradePaths }

    nonisolated static func modifiedUpgradePaths(from steps: [String]) -> [String] {
        AccountUpgrade.modifiedUpgradePaths(from: steps)
    }

    private func isUpgradeLocked(for target: String) -> Bool {
        switch upgradeRetryLock {
        case .skipNextOrdinaryBoot(let locked, _), .lockedForSession(let locked):
            return locked == target
        case nil:
            return false
        }
    }

    /// A maintenance VM that is already claimed as unstopped cannot be joined, even before its
    /// `runOffline` call returns and the upgrade task marks the account wedged.
    var canJoinUpgrade: Bool {
        !admissionClosed && !stopWedged && upgradeTask != nil && vmState == .starting &&
            !MediaOccupancy.shared.occupies(paths.accountDir(id))
    }
    var operationStatus: String? {
        if upgradeTask != nil { return vmState == .stopping ? "正在关机…" : "正在启动…" }
        return operation?.kind.status
    }

    /// Independent of base image provisioning: requires only a supported bundled manifest.
    /// Verify or fetch the delta before opening a journal or giving maintenance access to the disk.
    /// Pre-boot failures remain retryable; guest disk shortages allow one ordinary
    /// boot before retrying; deterministic skips or crashes lock for this app run.
    func beginUpgradeIfReady(registration: DesktopAppRegistration.Inspection,
                             displayPixels: CGSize?, bootLabel: String?,
                             bootPurpose: VMBootPurpose,
                             completion: ((Result<Void, Error>) -> Void)?) -> Bool {
        guard let manifest = upgradeManifest(), !isUpgradeLocked(for: manifest.diskID),
              config.needsSystemUpgrade(to: manifest.diskID), !restorePending,
              registration.permitsDevice, registration.matchedRecord?.pending == nil else { return false }
        let upgrade = AccountUpgrade(manifest: manifest, paths: paths, id: id)
        guard upgrade.supported, let owner = beginOperation(.desktopApps) else { return false }
        if upgradeRetryLock != nil {
            upgradeRetryLock = nil
            systemUpgradeSkip = nil
        }
        upgradeModifiedPaths = []
        if let completion { upgradeWaiters.append(completion) }
        bootText = "正在启动…"
        vmState = .starting
        let task = Task { [self] in
            var failure: Error?
            var paused = false
            var modified = false
            var beganTransaction = false
            var maintenanceStarted = false
            do {
                try Task.checkCancellation()
                try upgrade.checkSpace()
                if try await prepareUpgradePackages(upgrade) {
                    try Task.checkCancellation()
                    guard operation == owner else { throw CancellationError() }
                    try upgrade.checkSpace()
                    beganTransaction = true
                    let directory = try store.beginUpgrade(owner, target: manifest.diskID)
                    try await runUpgrade(upgrade, in: directory, owner: owner) {
                        maintenanceStarted = true
                    }
                    try Task.checkCancellation()
                    guard operation == owner else { throw CancellationError() }
                    try store.commitUpgrade(owner, target: manifest.diskID)
                } else {
                    paused = true
                }
            } catch AccountUpgrade.Outcome.modified {
                // An unknown default is a skip, never a successful upgrade.
                modified = true
            } catch {
                failure = error
            }
            // runOffline awaits terminal VZ state, bounded. A stop it could not confirm leaves the
            // maintenance VM claimed: keep the disk, the journal and (outside quit) the permit.
            if MediaOccupancy.shared.occupies(paths.accountDir(id)) {
                holdUnstoppedUpgrade(owner: owner, target: manifest.diskID)
                return
            }
            // During quit the store is sealed; launch recovery owns the journal.
            if operation == owner {
                do {
                    if let settled = try store.recoverAccount(id, owner: owner) { config = settled }
                } catch { failure = error }
                desktopApps.refreshRegistration()
            }
            let waiters = upgradeWaiters
            upgradeWaiters.removeAll()
            let complete: (Result<Void, Error>) -> Void = { result in waiters.forEach { $0(result) } }
            upgradeTask = nil
            vmState = .stopped
            bootText = nil
            finishOperation(owner)
            if Task.isCancelled || admissionClosed {
                if maintenanceStarted {
                    upgradeRetryLock = .lockedForSession(target: manifest.diskID)
                }
                complete(.failure(CancellationError()))
            } else if store.transactionPending(id) {
                upgradeRetryLock = .lockedForSession(target: manifest.diskID)
                systemUpgradeSkip = .failed
                let error = AccountStore.StoreError.transactionPending(id)
                lastError = error.description
                complete(.failure(error))
            } else if let failure {
                switch failure {
                case AccountUpgrade.Outcome.guestSpace:
                    upgradeRetryLock = .skipNextOrdinaryBoot(target: manifest.diskID, ordinaryBootActive: false)
                    systemUpgradeSkip = nil
                case ComponentDownloader.Failure.insufficientDiskSpace:
                    break
                default:
                    if beganTransaction {
                        upgradeRetryLock = .lockedForSession(target: manifest.diskID)
                        systemUpgradeSkip = .failed
                    }
                }
                let message = AccountUpgrade.failureMessage(failure)
                lastError = message
                complete(.failure(RuntimeError(message)))
            } else if modified {
                upgradeRetryLock = .lockedForSession(target: manifest.diskID)
                systemUpgradeSkip = .modified
                startImpl(displayPixels: displayPixels, bootText: bootLabel, owner: nil,
                          bootNetworkOverride: nil, desktopMaintenance: false,
                          bootPurpose: bootPurpose, skipUpgrade: true, completion: complete)
            } else if paused {
                // Category 1: a paused cache miss boots normally now and stays eligible next start.
                startImpl(displayPixels: displayPixels, bootText: bootLabel, owner: nil,
                          bootNetworkOverride: nil, desktopMaintenance: false,
                          bootPurpose: bootPurpose, skipUpgrade: true, completion: complete)
            } else {
                upgradeRetryLock = nil
                systemUpgradeSkip = nil
                upgradeModifiedPaths = []
                startImpl(displayPixels: displayPixels, bootText: bootLabel, owner: nil,
                          bootNetworkOverride: nil, desktopMaintenance: false,
                          bootPurpose: bootPurpose, skipUpgrade: true, completion: complete)
            }
        }
        upgradeTask = task
        registerOperationCancel { task.cancel() }
        return true
    }

    /// Fails every joined start once and waits, independently of any task, for VZ to confirm the
    /// maintenance VM stopped. Only a late stop seen while writes stay open and this operation still
    /// owns the account may recover; otherwise the journal waits for the next launch.
    private func holdUnstoppedUpgrade(owner: OperationPermit, target: String) {
        let waiters = upgradeWaiters
        upgradeWaiters.removeAll()
        upgradeTask = nil
        stopWedged = true
        vmState = .stopping
        bootText = nil
        upgradeRetryLock = .lockedForSession(target: target)
        systemUpgradeSkip = .failed
        let error = RuntimeError("环境未能停止，请重启 cchouse")
        lastError = error.description
        let result: Error = Task.isCancelled || admissionClosed ? CancellationError() : error
        MediaOccupancy.shared.whenReleased(paths.accountDir(id)) { [weak self] in
            guard let self, self.stopWedged, self.vm == nil, self.operation == owner,
                  !self.admissionClosed, self.store.accountWritesOpen else { return }
            do {
                if let settled = try self.store.recoverAccount(self.id, owner: owner) { self.config = settled }
                self.lastError = nil
            } catch {
                self.lastError = UserErrorFormatter.message(error)
            }
            self.desktopApps.refreshRegistration()
            self.stopWedged = false
            self.vmState = .stopped
            self.finishOperation(owner)
        }
        waiters.forEach { $0(.failure(result)) }
    }

    private func runUpgrade(_ plan: AccountUpgrade, in directory: URL, owner: OperationPermit,
                            onMaintenanceBoot: () -> Void) async throws {
        let log = AccountUpgrade.Log()
        let recordedSteps = OSAllocatedUnfairLock(initialState: [String]())
        var result: ProvisioningResult?
        defer { log.save(paths: paths, id: id, result: result) }
        let step: @Sendable (String) -> Void = { name in
            log.record(name)
            recordedSteps.withLock { if $0.count < 96 { $0.append(name) } }
        }
        func boot() async throws -> ProvisioningResult {
            #if DEBUG
            if let runUpgradeForTesting {
                onMaintenanceBoot()
                return try await runUpgradeForTesting(step)
            }
            #endif
            let upgrade = try await plan.stage(in: directory)
            try Task.checkCancellation()
            try plan.checkSpace()
            guard owner == operation, !admissionClosed, vm == nil, vmState == .starting else { throw CancellationError() }
            let source = try store.upgradeConfig(owner)
            let built = try VMFactory.make(.init(config: source, paths: paths, network: .offline,
                                                 displayPixels: CGSize(width: 1280, height: 800),
                                                 consoleLog: paths.logsDir(id).appendingPathComponent("console.log"),
                                                 guestBinDir: upgrade.bin, desktopMaintenance: true, upgrade: upgrade))
            onMaintenanceBoot()
            return try await ProvisioningVM().runOffline(built.config, pipe: upgrade.pipe,
                                                         media: [paths.accountDir(id), directory],
                                                         permit: owner, onStep: step)
        }
        let outcome = try await boot()
        result = outcome
        if outcome.didShutDownCleanly, !outcome.sawCompletionMarker {
            if outcome.scriptExitCode == 78 {
                upgradeModifiedPaths = Self.modifiedUpgradePaths(from: recordedSteps.withLock { $0 })
                throw AccountUpgrade.Outcome.modified
            }
            if outcome.scriptExitCode == 73, let gb = log.shortfall { throw AccountUpgrade.Outcome.guestSpace(gb) }
        }
        guard outcome.succeeded else { throw ProvisioningError.invalidComponents }
    }

    func startDesktopMaintenance(owner: OperationPermit) async throws {
        try Task.checkCancellation()
        try requireStopped(owner)
        let box = StartContinuationBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard box.install(continuation) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                start(bootText: "正在离线卸载桌面应用…", owner: owner, bootNetworkOverride: .offline,
                      desktopMaintenance: true) { result in
                    box.resume(with: result)
                }
            }
        } onCancel: {
            box.cancel()
            Task { @MainActor [weak self] in
                guard let self, !box.wasCompletedSuccessfully else { return }
                self.stop(owner: owner)
            }
        }
    }

    func resetDisks(owner: OperationPermit) async throws {
        try requireStopped(owner)
        let store = self.store, id = self.id
        let generation = config.generation
        let result: (AccountConfig?, Error?) = await Task.detached(priority: .userInitiated) {
            do {
                return (try store.reset(id, owner: owner), nil)
            } catch let resetError {
                do {
                    let recovered = try store.recoverAccount(id, owner: owner)
                    return (recovered, recovered.map { $0.generation > generation } == true ? nil : resetError)
                } catch {
                    return (nil, error)
                }
            }
        }.value
        try requireStopped(owner)
        desktopApps.refreshRegistration()
        if let updated = result.0 {
            config = updated
            systemUpgradeSkip = nil
            upgradeRetryLock = nil
            upgradeModifiedPaths = []
            refreshRestoreMarkers()
        }
        if let error = result.1 { throw error }
        // A rollback can also return a config. Only a committed reset retires the old disk's grant.
        deferredDesktopGrant = nil
        desktopGrantFailed = false
    }
}

import CCHCore
import Foundation
import os

// Offline maintenance: system component upgrades, desktop maintenance boots and disk reset. Each
// runs under one operation permit and leaves the disk claimed while its VM has not confirmed a stop.

extension AccountRuntime {
    enum SystemUpdateIssue: Equatable {
        case diskMismatch, unreadable, pending, modified, macSpace, guestSpace, download, preparation, installation

        static func failure(_ error: Error, beganTransaction: Bool) -> Self? {
            switch error {
            case is CancellationError: nil
            case let url as URLError where url.code == .cancelled: nil
            case AccountUpgrade.Outcome.guestSpace: .guestSpace
            case ComponentDownloader.Failure.insufficientDiskSpace: .macSpace
            case let posix as POSIXError where posix.code == .ENOSPC: .macSpace
            case is URLError, ComponentDownloader.Failure.sourcesExhausted: .download
            default: beganTransaction ? .installation : .preparation
            }
        }
    }

    enum BrowserUpdateIssue: Equatable {
        case blocked, macSpace, guestSpace, preparation, installation

        static func failure(_ error: Error, attempted: Bool) -> Self? {
            switch error {
            case is CancellationError: nil
            case let url as URLError where url.code == .cancelled: nil
            case AccountUpgrade.Outcome.guestSpace: .guestSpace
            case ComponentDownloader.Failure.insufficientDiskSpace: .macSpace
            case let posix as POSIXError where posix.code == .ENOSPC: .macSpace
            default: attempted ? .installation : .preparation
            }
        }
    }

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

    var systemUpgradeTarget: String? {
        upgradeManifest().flatMap { AccountUpgrade.systemTarget(for: config, manifest: $0) }
    }

    var isUpgradeEligibleIgnoringSkip: Bool {
        !restorePending && systemUpgradeTarget != nil
    }

    /// True when this account's system components can be upgraded automatically on start/restart.
    var canAutoUpgradeSystem: Bool {
        systemUpgradeSkip == nil && isUpgradeEligibleIgnoringSkip
    }

    func clearUpgradeSkipForRetry() {
        systemUpdateIssue = nil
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

    private func browserPlan(_ upgrade: AccountUpgrade, owner: OperationPermit,
                             candidate: inout AccountTxn.BrowserUpdate?) async throws -> AccountTxn.BrowserUpdate? {
        let previous = browserUpdateIssue
        browserUpdateIssue = nil
        guard let target = upgrade.browserTarget, let browserPackagesReady else { return nil }
        let disk = paths.disk(id)
        let before = config, identity = try ProvisioningMedia.fingerprint(disk)
        let actual = try await readBrowserVersion(disk)
        try Task.checkCancellation()
        let pair = actual.map { AccountTxn.BrowserUpdate(source: $0, target: target) }
        // Only a stopped-disk reading proves there is a supported update. A config hint
        // or a retry marker alone cannot tell us whether an earlier attempt failed.
        var ready = false
        if let pair, pair.supported {
            candidate = pair
            if try await Task.detached(priority: .utility, operation: {
                try upgrade.browserAttempt(pair, record: false)
            }).value {
                ready = try await browserPackagesReady(upgrade)
            } else if previous?.pair == pair {
                browserUpdateIssue = previous
            }
        }
        guard let pair, ready else {
            // A hint-write error on a cache miss is not an installation failure.
            candidate = nil
            try Task.checkCancellation()
            config = try store.recordInstalledBrowser(actual, before: before, disk: identity, owner: owner)
            return nil
        }
        try Task.checkCancellation()
        guard operation == owner, !admissionClosed, try ProvisioningMedia.fingerprint(disk) == identity,
              try upgrade.browserAttempt(pair, record: true) else { return nil }
        // An absent hint needs no write before the transaction. Reconcile
        // conflicting hints only after the stopped disk and cache checks.
        if before.browserVersion != nil {
            config = try store.recordInstalledBrowser(actual, before: before, disk: identity, owner: owner)
        }
        return pair
    }

    /// Full upgrades retain their original download and failure policy. Browser
    /// maintenance is optional and can only consume already verified local files.
    func beginUpgradeIfReady(registration: DesktopAppRegistration.Inspection,
                             displayPixels: CGSize?, bootLabel: String?,
                             bootPurpose: VMBootPurpose,
                             completion: ((Result<Void, Error>) -> Void)?) -> Bool {
        guard !restorePending, registration.permitsDevice, registration.matchedRecord?.pending == nil,
              let manifest = upgradeManifest() ?? browserManifest() else {
            browserUpdateIssue = nil
            systemUpdateIssue = nil
            if !restorePending, let target = systemUpgradeTarget {
                switch registration {
                case .diskMismatch: systemUpdateIssue = (target, .diskMismatch)
                case .unreadable: systemUpdateIssue = (target, .unreadable)
                case .matched(let record) where record.pending != nil: systemUpdateIssue = (target, .pending)
                case .absent, .matched: break
                }
            }
            return false
        }
        let upgrade = AccountUpgrade(manifest: manifest, paths: paths, id: id)
        let target = AccountUpgrade.systemTarget(for: config, manifest: manifest)
        let system = target.map { !isUpgradeLocked(for: $0) } ?? false
        let targetID = target ?? manifest.diskID
        guard system || (browserPackagesReady != nil && upgrade.browserTarget != nil
                          && (!isUpgradeLocked(for: targetID) || systemUpgradeSkip == .modified)),
              let owner = beginOperation(.desktopApps) else { return false }
        if system {
            clearUpgradeSkipForRetry()
            browserUpdateIssue = nil
        }
        if let completion { upgradeWaiters.append(completion) }
        bootText = "正在启动…"
        vmState = .starting
        let task = Task { [self] in
            var failure: Error?
            var preparationIssue: SystemUpdateIssue?
            var candidate: AccountTxn.BrowserUpdate?
            var paused = false
            var modified = false
            var beganTransaction = false
            var maintenanceStarted = false
            let original = config
            var browser: AccountTxn.BrowserUpdate?
            var blocked = false
            var inode: UInt32?
            do {
                try Task.checkCancellation()
                try upgrade.checkSpace()
                if system {
                    browser = nil
                    paused = try await !prepareUpgradePackages(upgrade)
                } else {
                    browser = try await browserPlan(upgrade, owner: owner, candidate: &candidate)
                    paused = browser == nil
                }
                if !paused {
                    try Task.checkCancellation()
                    guard operation == owner else { throw CancellationError() }
                    try upgrade.checkSpace()
                    let plan = browser.map(AccountTxn.UpgradePlan.browser) ?? .system(targetID)
                    beganTransaction = true
                    let directory = try store.beginUpgrade(owner, plan: plan)
                    try await runUpgrade(upgrade, in: directory, owner: owner, browser: browser) {
                        maintenanceStarted = true
                        // Keep the switch busy during ordinary startup probes and staging.
                        browserMaintenance = browser != nil
                    }
                    try Task.checkCancellation()
                    guard operation == owner else { throw CancellationError() }
                    try store.commitUpgrade(owner, plan: plan)
                }
            } catch AccountUpgrade.Outcome.modified {
                // An unknown default is a skip, never a successful upgrade.
                modified = true
            } catch AccountUpgrade.Outcome.blocked(let number) {
                blocked = true
                inode = number
            } catch let error where system && !beganTransaction && bootPurpose == .standard
                && original.proxy?.isPendingBinding != true
                && !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                // Before the transaction, even a permanent download or cache
                // failure only prevents maintenance. Boot the untouched disk
                // after the usual recovery, ownership and cancellation checks.
                preparationIssue = .failure(error, beganTransaction: false)
            } catch {
                failure = error
            }
            browserMaintenance = false
            // runOffline awaits terminal VZ state, bounded. A stop it could not confirm leaves the
            // maintenance VM claimed: keep the disk, the journal and (outside quit) the permit.
            if MediaOccupancy.shared.occupies(paths.accountDir(id)) {
                holdUnstoppedUpgrade(owner: owner, target: system ? targetID : nil)
                return
            }
            // During quit the store is sealed; launch recovery owns the journal.
            var safeToBoot = false
            if operation == owner {
                do {
                    let settled = try store.recoverAccount(id, owner: owner)
                    if let settled {
                        config = settled
                        // Keep the v1 commit unchanged. Only after retirement can
                        // a previously recorded hint follow the verified full upgrade.
                        if system, settled.effectiveBaseDiskID == targetID, settled.browserVersion != nil,
                           let target = upgrade.browserTarget, target != settled.browserVersion,
                           let disk = try? ProvisioningMedia.fingerprint(paths.disk(id)),
                           let corrected = try? store.recordInstalledBrowser(target, before: settled, disk: disk, owner: owner) {
                            config = corrected
                        }
                    }
                    safeToBoot = !maintenanceStarted || settled != nil
                    if blocked, let browser, settled != nil, !Task.isCancelled {
                        let disk = paths.disk(id), number = inode
                        let condition = try? await Task.detached(priority: .utility) {
                            try LinuxBootFiles.browserCondition(on: disk, inode: number)
                        }.value
                        if let condition, operation == owner, !admissionClosed {
                            _ = try? upgrade.browserAttempt(browser, record: true, block: .init(inode: number, condition: condition))
                        }
                    }
                    if Task.isCancelled, safeToBoot, let browser, original.browserVersion != nil,
                       original.browserVersion != browser.source, config.browserVersion == browser.source {
                        try store.cancelBrowserCorrection(original, source: browser.source, owner: owner)
                        config = original
                    }
                } catch {
                    safeToBoot = false
                    failure = error
                }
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
                if system && maintenanceStarted {
                    upgradeRetryLock = .lockedForSession(target: targetID)
                }
                complete(.failure(CancellationError()))
            } else if !safeToBoot || store.transactionPending(id) {
                if system {
                    upgradeRetryLock = .lockedForSession(target: targetID)
                    systemUpgradeSkip = .failed
                }
                let error = AccountStore.StoreError.transactionPending(id)
                lastError = error.description
                complete(.failure(error))
            } else if system, let failure {
                if let issue = SystemUpdateIssue.failure(failure, beganTransaction: beganTransaction),
                   config.effectiveBaseDiskID != targetID {
                    systemUpdateIssue = (targetID, issue)
                }
                switch failure {
                case AccountUpgrade.Outcome.guestSpace:
                    upgradeRetryLock = .skipNextOrdinaryBoot(target: targetID, ordinaryBootActive: false)
                    systemUpgradeSkip = nil
                case ComponentDownloader.Failure.insufficientDiskSpace:
                    break
                default:
                    if beganTransaction {
                        upgradeRetryLock = .lockedForSession(target: targetID)
                        systemUpgradeSkip = .failed
                    }
                }
                let message = AccountUpgrade.failureMessage(failure)
                lastError = message
                complete(.failure(RuntimeError(message)))
            } else {
                // Report only after safe recovery. A committed update may have thrown during cleanup.
                if let preparationIssue { systemUpdateIssue = (targetID, preparationIssue) }
                if let candidate, !beganTransaction || config.browserVersion != candidate.target {
                    if blocked {
                        browserUpdateIssue = (candidate, .blocked)
                    } else if let failure, let reason = BrowserUpdateIssue.failure(failure, attempted: browser != nil) {
                        browserUpdateIssue = (candidate, reason)
                    }
                }
                // A modified system file only rules out the full upgrade. After
                // rollback, re-enter once with that path locked for this session.
                let tryBrowser = system && modified
                if tryBrowser {
                    systemUpdateIssue = (targetID, .modified)
                    upgradeRetryLock = .lockedForSession(target: targetID)
                    systemUpgradeSkip = .modified
                }
                startImpl(displayPixels: displayPixels, bootText: bootLabel, owner: nil,
                          bootNetworkOverride: nil, desktopMaintenance: false,
                          bootPurpose: bootPurpose, skipUpgrade: !tryBrowser, completion: complete)
            }
        }
        upgradeTask = task
        registerOperationCancel { task.cancel() }
        return true
    }

    /// Fails every joined start once and waits, independently of any task, for VZ to confirm the
    /// maintenance VM stopped. Only a late stop seen while writes stay open and this operation still
    /// owns the account may recover; otherwise the journal waits for the next launch.
    private func holdUnstoppedUpgrade(owner: OperationPermit, target: String?) {
        let waiters = upgradeWaiters
        upgradeWaiters.removeAll()
        upgradeTask = nil
        stopWedged = true
        vmState = .stopping
        bootText = nil
        if let target {
            upgradeRetryLock = .lockedForSession(target: target)
            systemUpgradeSkip = .failed
        }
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
                            browser: AccountTxn.BrowserUpdate?, onMaintenanceBoot: () -> Void) async throws {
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
            let upgrade = try await plan.stage(in: directory, browser: browser)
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
                                                         permit: owner, browser: browser != nil, onStep: step)
        }
        let outcome = try await boot()
        result = outcome
        if outcome.didShutDownCleanly, !outcome.sawCompletionMarker {
            if outcome.scriptExitCode == 78 {
                let steps = recordedSteps.withLock { $0 }
                if browser != nil {
                    let prefix = "browser-inode-"
                    let stamp = steps.last { $0.hasPrefix(prefix) }.flatMap { UInt32($0.dropFirst(prefix.count)) }
                    throw AccountUpgrade.Outcome.blocked(stamp)
                }
                upgradeModifiedPaths = Self.modifiedUpgradePaths(from: steps)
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
            clearUpgradeSkipForRetry()
            browserUpdateIssue = nil
            refreshRestoreMarkers()
        }
        if let error = result.1 { throw error }
        // A rollback can also return a config. Only a committed reset retires the old disk's grant.
        deferredDesktopGrant = nil
        desktopGrantFailed = false
    }
}

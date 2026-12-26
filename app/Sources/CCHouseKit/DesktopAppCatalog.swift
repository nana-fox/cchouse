import CCHCore
import Combine
import Foundation

/// One catalog per data root. Refreshes the signed index automatically in the background on startup,
/// when observed account disk IDs change, or when the cached index is stale/missing a disk ID,
/// while keeping connection and network hot paths non-blocking.
@MainActor
final class DesktopAppCatalog: ObservableObject {
    @Published private(set) var index: DesktopAppIndex?
    private(set) var indexReadError: DesktopAppError?
    @Published private(set) var library: DesktopAppLibrary?
    @Published private(set) var refreshing = false
    private(set) var revocations: [DesktopRevocation]?
    private(set) var lastVerifiedRevocations: [DesktopRevocation] = []
    var artifacts: DesktopArtifactStore
    var refreshTimeout: Duration = .seconds(20)
    var openRefreshTimeout: Duration = .seconds(15)
    var backgroundRefreshCooldown: Duration = .seconds(60)
    var backgroundRefreshInterval: Duration = .seconds(60 * 60)
    nonisolated static func defaultAutoRefreshEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isUnderTest: Bool = SecretStorePolicy.isUnderTest
    ) -> Bool {
        !isUnderTest && environment["CCH_UI_PREVIEW"] != "1"
    }

    var autoRefreshEnabled: Bool = DesktopAppCatalog.defaultAutoRefreshEnabled()
    var allowsBackgroundAutoRefresh: Bool {
        autoRefreshEnabled || artifacts.https.testProtocol != nil
    }
    private var acceptedOnline: (ContinuousClock.Instant, Date)?
    private var lastBackgroundRefreshAttempt: ContinuousClock.Instant?
    private var lastAttemptedMissingDiskIDs: Set<String> = []
    // Removal fixtures can wait for startup maintenance to release the nonblocking catalog lock.
    private(set) var startupSweep: Task<Void, Never>?
    private(set) var backgroundRefreshTask: Task<Void, Never>?
    private(set) var orphanReclamationTask: Task<Set<String>, Never>?
    private(set) var iconPrefetchTask: Task<Void, Never>?
    private var refreshTask: Task<DesktopAppIndex, Error>?
    private var accounts = NSHashTable<AccountRuntime>.weakObjects()
    private var accountConfigSinks: [ObjectIdentifier: AnyCancellable] = [:]
    private var activeCacheDigests: Set<String> = []
    private var activeCacheDiskIDs: Set<String> = []
    // Main-actor admission spans download and installation. The existing VM-bound
    // pending job outlives a cancelled or timed-out host task until reconciliation.
    var hasActiveDesktopInstall: Bool { hasActiveDesktopInstall(excludingPendingFor: nil) }

    func hasActiveDesktopInstall(excludingPendingFor retry: AccountRuntime?) -> Bool {
        // Only the coordinator may let a retry reach install() to reconcile its own job.
        // A live host task still blocks admission, even on the same runtime.
        accounts.allObjects.contains { rt in
            rt === retry ? rt.desktopApps.installing : rt.desktopApps.installInProgress
        }
    }

    private var removingInFlight = false

    init(paths: CCHPaths) {
        let artifacts = DesktopArtifactStore(paths: paths)
        self.artifacts = artifacts
        reload()
        startupSweep = Task { @MainActor [weak self] in
            let reclaimed = await Task.detached(priority: .utility) {
                let retained = DesktopAppCatalog.startupRetainedDiskIDs(paths: paths)
                return (try? artifacts.reclaimOrphanBundles(retainingDiskIDs: retained)) ?? []
            }.value
            guard let self, !reclaimed.isEmpty else { return }
            self.reload()
            self.notifyAccounts()
        }
        if allowsBackgroundAutoRefresh {
            _ = refreshInBackgroundIfNeeded()
        }
    }

    func attach(_ runtime: AccountRuntime) {
        accounts.add(runtime)
        pruneDeadAccountSinks()
        let key = ObjectIdentifier(runtime)
        if accountConfigSinks[key] == nil {
            var previousDiskID = runtime.config.desktopDiskID
            accountConfigSinks[key] = runtime.$config
                .map(\.desktopDiskID)
                .removeDuplicates()
                .dropFirst()
                .sink { [weak self] nextDiskID in
                    guard let self, nextDiskID != previousDiskID else { return }
                    previousDiskID = nextDiskID
                    self.handleObservedDiskIDsChanged()
                }
        }
        if allowsBackgroundAutoRefresh, let diskID = runtime.config.desktopDiskID {
            _ = refreshInBackgroundIfNeeded(forDiskIDs: [diskID])
        }
    }

    func activeAccountDiskIDs() -> Set<String> {
        Set(accounts.allObjects.compactMap(\.config.desktopDiskID))
    }

    /// Upgrade target disk IDs for attached auto-upgradable legacy accounts that still exist on disk.
    func upgradeTargetDiskIDs() -> Set<String> {
        var ids = Set<String>()
        let fm = FileManager.default
        for rt in accounts.allObjects where rt.isUpgradeEligibleIgnoringSkip {
            let configPath = artifacts.paths.accountDir(rt.id).appendingPathComponent("config.json").path
            guard fm.fileExists(atPath: configPath) else { continue }
            if let target = rt.systemUpgradeTarget {
                ids.insert(target)
            }
        }
        return ids
    }

    /// Disk IDs that orphan reclamation must preserve for attached accounts still present on disk:
    /// their current desktop disk IDs plus upgrade target disk IDs for auto-upgradable legacy accounts.
    func retainedDiskIDs() -> Set<String> {
        let fm = FileManager.default
        var ids = Set<String>()
        for rt in accounts.allObjects {
            let configPath = artifacts.paths.accountDir(rt.id).appendingPathComponent("config.json").path
            guard fm.fileExists(atPath: configPath) else { continue }
            if let diskID = rt.config.desktopDiskID {
                ids.insert(diskID)
            }
        }
        ids.formUnion(upgradeTargetDiskIDs())
        return ids
    }

    /// Reads persisted account configs plus local `base/manifest.json` (and bundled `runtime-manifest.json`)
    /// so a pre-cached bundle targeting the upgrade base disk of an auto-upgradable legacy account is not
    /// reclaimed before accounts attach or before the user clicks 安装并打开.
    nonisolated static func startupRetainedDiskIDs(paths: CCHPaths) -> Set<String> {
        var candidates = Set<String>()
        if let baseData = try? Data(contentsOf: paths.baseManifest),
           let base = try? BaseManifest.decode(baseData),
           PluginRules.validDigest(base.diskID) {
            candidates.insert(base.diskID)
        }
        var bundled: RuntimeManifest?
        if let bundledURL = Bundle.main.url(forResource: "runtime-manifest", withExtension: "json"),
           let data = try? Data(contentsOf: bundledURL),
           let manifest = try? JSONDecoder().decode(RuntimeManifest.self, from: data),
           (try? manifest.validate()) != nil,
           AccountUpgrade.supports(manifest),
           PluginRules.validDigest(manifest.diskID) {
            bundled = manifest
        }
        guard bundled != nil || !candidates.isEmpty else { return [] }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: paths.accountsDir, includingPropertiesForKeys: nil) else {
            return []
        }
        var retained = Set<String>()
        for dir in entries {
            let configURL = dir.appendingPathComponent("config.json")
            guard let data = try? Data(contentsOf: configURL),
                  let config = try? AccountConfig.decode(data) else { continue }
            if let bundled, let target = AccountUpgrade.systemTarget(for: config, manifest: bundled) {
                retained.insert(target)
            }
            for target in candidates where config.needsSystemUpgrade(to: target) {
                retained.insert(target)
            }
        }
        return retained
    }

    func supportsDiskID(_ diskID: String, in index: DesktopAppIndex? = nil) -> Bool {
        guard let index = index ?? self.index,
              let app = index.apps.first else { return false }
        return app.variants.contains { $0.baseDiskID == diskID }
    }

    func missingDiskIDs(from diskIDs: Set<String>, in index: DesktopAppIndex? = nil) -> Set<String> {
        guard !diskIDs.isEmpty else { return [] }
        guard let index = index ?? self.index,
              let app = index.apps.first else { return diskIDs }
        let supported = Set(app.variants.map(\.baseDiskID))
        return diskIDs.subtracting(supported)
    }

    func needsRefresh(forDiskIDs diskIDs: Set<String> = [], now: Date? = nil) -> Bool {
        let currentTime = now ?? artifacts.now()
        guard let index else { return true }
        if currentTime >= index.expires { return true }
        if !missingDiskIDs(from: diskIDs, in: index).isEmpty { return true }
        guard let (when, expires) = acceptedOnline else { return true }
        if currentTime >= expires { return true }
        return when.duration(to: .now) >= backgroundRefreshInterval
    }

    func reload() {
        do {
            index = try artifacts.acceptedIndex()
            indexReadError = nil
        } catch {
            indexReadError = error as? DesktopAppError
            index = nil
        }
        revocations = try? artifacts.readRevocations()
        if let revocations { lastVerifiedRevocations = revocations }
        library = try? artifacts.library()
        prefetchIcons(for: index)
    }

    private func prefetchIcons(for index: DesktopAppIndex?) {
        guard allowsBackgroundAutoRefresh, let index else { return }
        let refs = index.apps.compactMap(\.icon)
        guard !refs.isEmpty else { return }
        let paths = artifacts.paths
        let https = artifacts.https
        iconPrefetchTask?.cancel()
        iconPrefetchTask = Task.detached(priority: .utility) {
            for ref in refs {
                guard !Task.isCancelled else { return }
                _ = await PluginIcon.shared.prefetch(ref, category: .app, in: paths, https: https)
            }
        }
    }

    #if DEBUG
    func setIndexForTesting(_ verified: DesktopAppIndex, library: DesktopAppLibrary? = nil) {
        index = verified
        indexReadError = nil
        if let library { self.library = library }
        if revocations == nil { revocations = verified.revoked }
        lastVerifiedRevocations = verified.revoked
    }
    #endif

    func refresh() async throws -> DesktopAppIndex {
        try await refresh(timeout: refreshTimeout)
    }

    func refresh(timeout: Duration) async throws -> DesktopAppIndex {
        if let refreshTask { return try await refreshTask.value }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let artifacts = self.artifacts
        lastBackgroundRefreshAttempt = .now
        let network = Task.detached(priority: .userInitiated) {
            try await artifacts.fetchPreferredIndex(deadline: deadline)
        }
        let work = Task { @MainActor in
            defer {
                refreshTask = nil
                refreshing = false
                // The high-water write may have survived a failed envelope write.
                reload()
                notifyAccounts()
            }
            let verified = try await network.value
            acceptedOnline = (.now, verified.expires)
            lastAttemptedMissingDiskIDs = missingDiskIDs(
                from: lastAttemptedMissingDiskIDs.union(activeAccountDiskIDs()),
                in: verified
            )
            return verified
        }
        refreshTask = work
        refreshing = true
        return try await work.value
    }

    /// Triggers a non-blocking background index refresh if the cached index is missing, expired,
    /// stale, or missing any requested `disk_id`. Coalesces concurrent requests and applies a
    /// cooldown to avoid hammering the index endpoint unless a newly observed missing `disk_id` appears.
    @discardableResult
    func refreshInBackgroundIfNeeded(forDiskIDs diskIDs: Set<String> = [],
                                     force: Bool = false) -> Task<Void, Never>? {
        let targetDiskIDs = diskIDs.isEmpty ? activeAccountDiskIDs() : diskIDs
        if !force, !needsRefresh(forDiskIDs: targetDiskIDs) {
            return nil
        }
        if let existing = backgroundRefreshTask {
            return existing
        }
        if let inFlight = refreshTask {
            let joined = Task { @MainActor [weak self] in
                _ = try? await inFlight.value
                self?.backgroundRefreshTask = nil
            }
            backgroundRefreshTask = joined
            return joined
        }
        let missing = missingDiskIDs(from: targetDiskIDs)
        if !force, let lastAttempt = lastBackgroundRefreshAttempt,
           lastAttempt.duration(to: .now) < backgroundRefreshCooldown {
            let hasNewMissingDiskID = !missing.subtracting(lastAttemptedMissingDiskIDs).isEmpty
            if !hasNewMissingDiskID { return nil }
        }
        lastBackgroundRefreshAttempt = .now
        lastAttemptedMissingDiskIDs = missing
        let task = Task { @MainActor [weak self] in
            defer { self?.backgroundRefreshTask = nil }
            guard let self else { return }
            await self.startupSweep?.value
            guard !Task.isCancelled else { return }
            _ = try? await self.refresh(timeout: self.refreshTimeout)
        }
        backgroundRefreshTask = task
        return task
    }

    func handleObservedDiskIDsChanged(diskIDs: Set<String>? = nil) {
        let current = diskIDs ?? retainedDiskIDs()
        if allowsBackgroundAutoRefresh {
            _ = refreshInBackgroundIfNeeded(forDiskIDs: current)
        }
        _ = scheduleOrphanReclamation(retainingDiskIDs: current)
    }

    func refreshBeforeOpen(forDiskID diskID: String? = nil) async {
        let currentTime = artifacts.now()
        let diskCovered = diskID.map { supportsDiskID($0) } ?? true
        if let (when, expires) = acceptedOnline,
           when.duration(to: .now) < .seconds(24 * 60 * 60),
           currentTime < expires,
           diskCovered {
            reload()
            notifyAccounts()
            return
        }
        let waitDeadline = ContinuousClock.now.advanced(by: openRefreshTimeout)
        let fetchTimeout = max(refreshTimeout, openRefreshTimeout)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiter = OpenRefreshWaiter(continuation: continuation)
            let timer = Task {
                try? await Task.sleep(until: waitDeadline, clock: .continuous)
                waiter.finish()
            }
            Task {
                _ = try? await refresh(timeout: fetchTimeout)
                timer.cancel()
                waiter.finish()
            }
        }
        reload()
        notifyAccounts()
    }

    @MainActor
    private final class OpenRefreshWaiter {
        private var continuation: CheckedContinuation<Void, Never>?

        init(continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }

        func finish() {
            continuation?.resume()
            continuation = nil
        }
    }

    func cache(_ selection: DesktopArtifactStore.Selection, replacing previous: String? = nil,
               on accountDisk: URL? = nil,
               progress: (@Sendable (DesktopArtifactStore.DownloadProgress) -> Void)? = nil) async throws {
        activeCacheDigests.insert(selection.variant.manifestDigest)
        activeCacheDiskIDs.insert(selection.variant.baseDiskID)
        defer {
            activeCacheDigests.remove(selection.variant.manifestDigest)
            activeCacheDiskIDs.remove(selection.variant.baseDiskID)
            reload()
            notifyAccounts()
        }
        try await artifacts.cache(selection, replacing: previous, on: accountDisk, progress: progress)
        let retainDisks = activeCacheDiskIDs.union(upgradeTargetDiskIDs()).union([selection.variant.baseDiskID])
        let protectDigests = activeCacheDigests.union([selection.variant.manifestDigest])
        let store = artifacts
        _ = await Task.detached(priority: .utility) {
            let onDiskUpgradeTargets = DesktopAppCatalog.startupRetainedDiskIDs(paths: store.paths)
            _ = try? store.reclaimOrphanBundles(retainingDiskIDs: retainDisks.union(onDiskUpgradeTargets),
                                                protectedDigests: protectDigests)
        }.value
    }

    @discardableResult
    func reclaimOrphanBundles(retainingDiskIDs: Set<String> = [],
                              protectedDigests: Set<String> = []) async -> Set<String> {
        guard !removingInFlight, library?.entries.first?.state != .removing else { return [] }
        let retainDisks = activeCacheDiskIDs.union(upgradeTargetDiskIDs()).union(retainingDiskIDs)
        let protect = activeCacheDigests.union(protectedDigests)
        let store = artifacts
        let reclaimed = await Task.detached(priority: .utility) {
            let onDiskUpgradeTargets = DesktopAppCatalog.startupRetainedDiskIDs(paths: store.paths)
            return (try? store.reclaimOrphanBundles(retainingDiskIDs: retainDisks.union(onDiskUpgradeTargets),
                                                    protectedDigests: protect)) ?? []
        }.value
        if !reclaimed.isEmpty {
            reload()
            notifyAccounts()
        }
        return reclaimed
    }

    @discardableResult
    func scheduleOrphanReclamation(retainingDiskIDs: Set<String> = [],
                                   protectedDigests: Set<String> = []) -> Task<Set<String>, Never>? {
        guard !removingInFlight, library?.entries.first?.state != .removing else { return nil }
        if let existing = orphanReclamationTask { return existing }
        let task = Task { @MainActor [weak self] in
            defer { self?.orphanReclamationTask = nil }
            guard let self else { return Set<String>() }
            return await self.reclaimOrphanBundles(retainingDiskIDs: retainingDiskIDs,
                                                   protectedDigests: protectedDigests)
        }
        orphanReclamationTask = task
        return task
    }

    func remove(using runtimes: [AccountRuntime]) async throws {
        removingInFlight = true
        defer { removingInFlight = false }
        let pending = try artifacts.beginRemoval()
        if pending.isEmpty, library?.entries.isEmpty == true { return }
        reload()
        notifyAccounts()
        var failure: Error?
        for id in pending {
            do {
                if let runtime = runtimes.first(where: { $0.id == id }) {
                    try await runtime.desktopApps.uninstall()
                } else {
                    var info = stat()
                    guard lstat(artifacts.paths.accountDir(id).path, &info) == -1, errno == ENOENT
                    else { throw DesktopAppError.busy }
                }
                try artifacts.settledRemoval(id)
            } catch {
                failure = error
            }
        }
        defer { reload(); notifyAccounts() }
        if let failure { throw failure }
        try artifacts.finishRemoval()
    }

    private func pruneDeadAccountSinks() {
        let live = Set(accounts.allObjects.map(ObjectIdentifier.init))
        accountConfigSinks = accountConfigSinks.filter { live.contains($0.key) }
    }

    private func notifyAccounts() {
        for runtime in accounts.allObjects { runtime.desktopApps.catalogChanged() }
    }
}

extension DesktopArtifactStore {
    /// Fetches signed index v2 first, transparently falling back to signed v1 when v2 is unavailable.
    func fetchPreferredIndex(deadline: ContinuousClock.Instant) async throws -> DesktopAppIndex {
        do {
            let data = try await https.desktop(url: DesktopAppIndex.officialV2URL,
                                               limit: DesktopAppIndex.maxBytes,
                                               deadline: deadline)
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw DownloadTimeout() }
            return try accept(data)
        } catch let error as DesktopAppError where error == .rollback || error == .corruptState || error == .expired {
            throw error
        } catch is DownloadTimeout {
            throw DownloadTimeout()
        } catch is CancellationError {
            throw CancellationError()
        } catch let v2Error {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw DownloadTimeout() }
            let data = try await https.desktop(url: DesktopAppIndex.officialURL,
                                               limit: DesktopAppIndex.maxBytes,
                                               deadline: deadline)
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw DownloadTimeout() }
            do {
                return try accept(data)
            } catch DesktopAppError.rollback {
                if let candidate = try? DesktopAppIndex.verify(data, keys: keys, now: now()),
                   candidate.version == 1,
                   let previous = try? acceptedIndexState(),
                   previous.effectiveIndexVersion == 2,
                   candidate.serial == previous.serial {
                    throw v2Error
                }
                throw DesktopAppError.rollback
            }
        }
    }
}

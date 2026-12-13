import CCHCore
import Combine
import Foundation

/// One catalog per data root. A user action can refresh it; connection and network changes
/// consume the last committed ledger without making an HTTP request.
@MainActor
final class DesktopAppCatalog: ObservableObject {
    @Published private(set) var index: DesktopAppIndex?
    private(set) var indexReadError: DesktopAppError?
    @Published private(set) var library: DesktopAppLibrary?
    @Published private(set) var refreshing = false
    private(set) var revocations: [DesktopRevocation]?
    private(set) var lastVerifiedRevocations: [DesktopRevocation] = []
    let artifacts: DesktopArtifactStore
    private var acceptedOnline: (ContinuousClock.Instant, Date)?
    // Removal fixtures can wait for startup maintenance to release the nonblocking catalog lock.
    private(set) var startupSweep: Task<Void, Never>?
    private var refreshTask: Task<DesktopAppIndex, Error>?
    private var accounts = NSHashTable<AccountRuntime>.weakObjects()

    init(paths: CCHPaths) {
        let artifacts = DesktopArtifactStore(paths: paths)
        self.artifacts = artifacts
        reload()
        startupSweep = Task.detached(priority: .utility) { try? artifacts.sweepOrphans() }
    }

    func attach(_ runtime: AccountRuntime) {
        accounts.add(runtime)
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
        if let refreshTask { return try await refreshTask.value }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        let artifacts = self.artifacts
        let network = Task.detached(priority: .userInitiated) { try await artifacts.fetchIndex(deadline: deadline) }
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
            return verified
        }
        refreshTask = work
        refreshing = true
        return try await work.value
    }

    func refreshBeforeOpen() async {
        if let (when, expires) = acceptedOnline,
           when.duration(to: .now) < .seconds(24 * 60 * 60), Date() < expires {
            reload()
            notifyAccounts()
            return
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiter = OpenRefreshWaiter(continuation: continuation)
            let timer = Task {
                try? await Task.sleep(until: deadline, clock: .continuous)
                waiter.finish()
            }
            Task {
                _ = try? await refresh()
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
        defer { reload(); notifyAccounts() }
        try await artifacts.cache(selection, replacing: previous, on: accountDisk, progress: progress)
    }

    func remove(using runtimes: [AccountRuntime]) async throws {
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

    private func notifyAccounts() {
        for runtime in accounts.allObjects { runtime.desktopApps.catalogChanged() }
    }
}

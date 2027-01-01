import CCHCore
import Foundation

/// App entry points shared by ControlServer and the extension UI. Lock order is library lease,
/// account permit (one account at a time in ID order), then its revocation domain.
@MainActor
final class PluginManager {
    private unowned let model: AppModel
    private let artifacts: PluginArtifactStore
    // The library lease serializes replacements. Only this phase waits for guest trial cleanup.
    private(set) var activeTrialID: String?
    private var recoveryTask: Task<Void, Never>?
    private(set) var cachedIndex: PluginIndex?
    private(set) var iconPrefetchTask: Task<Void, Never>?
    private(set) var startupIndexRefreshTask: Task<Void, Never>?
    private let allowsStartupIndexRefresh: Bool

    init(model: AppModel, artifacts: PluginArtifactStore? = nil, autoRefreshIndex: Bool? = nil) {
        self.model = model
        let store = artifacts ?? PluginArtifactStore(paths: model.store.paths)
        self.artifacts = store
        self.allowsStartupIndexRefresh = autoRefreshIndex ?? (!SecretStorePolicy.isUnderTest || store.hasTestProtocol)
        cachedIndex = try? store.acceptedIndex()
        scheduleIconPrefetch(for: cachedIndex)
        scheduleStartupIndexRefreshIfNeeded()
    }

    var library: PluginLibrary? { model.store.pluginLibrary }

    func indexIcon(for id: String) -> IndexIconRef? {
        cachedIndex?.plugins.first(where: { $0.id == id })?.icon
    }

    func didAcceptIndex(_ index: PluginIndex) {
        cachedIndex = index
        model.objectWillChange.send()
        scheduleIconPrefetch(for: index)
    }

    private func scheduleIconPrefetch(for index: PluginIndex?) {
        guard !SecretStorePolicy.isUnderTest || artifacts.hasTestProtocol,
              let index, index.plugins.contains(where: { $0.icon != nil }) else { return }
        let store = artifacts
        iconPrefetchTask?.cancel()
        iconPrefetchTask = Task.detached(priority: .utility) {
            await store.prefetchIcons(for: index)
        }
    }

    /// Fast in-memory pre-check (zero disk I/O on MainActor): a startup index refresh is only considered
    /// when at least one installed plugin exists and `cachedIndex` is missing or expired.
    /// Once a fresh non-expired index is cached on disk, subsequent launches do not re-fetch `index-v2.json`
    /// even if a local/delisted plugin has no icon ref in that index.
    func shouldCheckStartupIndexRefresh() -> Bool {
        let hasInstalled = library?.plugins.contains(where: { $0.state == .installed }) ?? false
        guard hasInstalled else { return false }
        guard let index = cachedIndex else { return true }
        return artifacts.isExpired(index)
    }

    @discardableResult
    func scheduleStartupIndexRefreshIfNeeded() -> Task<Void, Never>? {
        guard allowsStartupIndexRefresh,
              startupIndexRefreshTask == nil,
              shouldCheckStartupIndexRefresh() else { return startupIndexRefreshTask }
        let installedSHAs = (library?.plugins ?? [])
            .filter { $0.state == .installed }
            .map(\.sha256)
        let store = artifacts
        let paths = model.store.paths
        let task = Task { @MainActor [weak self, weak weakModel = self.model] in
            defer { self?.startupIndexRefreshTask = nil }
            guard !Task.isCancelled, weakModel?.isQuitting == false else { return }
            let fetched: PluginIndex? = await Task.detached(priority: .utility) {
                let needsIcon = installedSHAs.contains { !PluginIcon.hasArtifactIcon(paths: paths, sha256: $0) }
                guard needsIcon, !Task.isCancelled else { return nil }
                return try? await store.fetchOfficialIndex()
            }.value
            guard !Task.isCancelled, let self, let model = weakModel, !model.isQuitting, let fetched else { return }
            self.didAcceptIndex(fetched)
        }
        startupIndexRefreshTask = task
        return task
    }

    private func publish(_ library: PluginLibrary?) {
        let previous = model.store.pluginLibrary
        guard previous != library else { return }
        model.store.pluginLibrary = library
        if previous?.plugins.filter({ $0.state == .installed }) != library?.plugins.filter({ $0.state == .installed }) {
            for runtime in model.runtimes { runtime.plugins.configurationChanged() }
        }
        model.objectWillChange.send()
        startRemovalRecovery()
    }

    private func read(_ lease: PluginArtifactStore.LibraryLease) throws -> PluginLibrary {
        do {
            let library = try artifacts.readLibrary(in: lease.directory)
            publish(library)
            return library
        } catch {
            publish(nil)
            throw error
        }
    }

    private func lock() throws -> PluginArtifactStore.LibraryLease {
        guard !model.isQuitting else { throw PluginControlError.busy }
        try model.store.ensureLayout()
        do { return try artifacts.tryLibraryLock() }
        catch PluginStoreError.pluginBusy { throw PluginControlError.libraryBusy }
        catch {
            publish(nil)
            throw PluginControlError.settingsUnreadable
        }
    }

    func list() throws -> [PluginSummary] {
        let library: PluginLibrary
        do {
            let lease = try lock()
            defer { withExtendedLifetime(lease) {} }
            library = try read(lease)
        } catch PluginControlError.libraryBusy {
            guard let cached = self.library else { throw PluginControlError.libraryBusy }
            library = cached
        }
        let paths = model.store.paths
        let snapshot = HostPluginActivation.snapshot(model.store.hostActivation, in: paths)
        let runtimes = model.runtimes.sorted { $0.id < $1.id }
        for runtime in runtimes { runtime.plugins.refreshListeners() }
        return library.plugins.sorted { $0.id < $1.id }.map { entry in
            PluginSummary(id: entry.id, name: entry.name, version: entry.version,
                          source: entry.source == .official ? .official : .local,
                          state: entry.state == .installed ? .installed : .removing,
                          accounts: runtimes.map {
                              let projection = $0.plugins.projection(entry)
                              let host = HostPluginActivation.row(snapshot, entry: entry, runtime: $0)
                              return PluginAccountSummary(account: $0.id, enabled: projection.enabled, state: projection.phase,
                                                          ownership: host.ownership, runtimeAvailability: host.runtimeAvailability)
                          })
        }
    }

    func addLocal(_ path: String) async throws -> PluginLibrary.Entry {
        let lease = try lock()
        defer { withExtendedLifetime(lease) {} }
        _ = try read(lease)
        let entry: PluginLibrary.Entry
        do { entry = try await artifacts.addLocal(URL(fileURLWithPath: path), lease: lease) }
        catch {
            if !model.isQuitting { _ = try? read(lease) }
            throw error
        }
        _ = try read(lease)
        return entry
    }

    private struct Change {
        let runtime: AccountRuntime
        let owner: AccountTxn.Permit
        let credential: PluginCredential?
        let initialState: AccountRuntime.VMState
        let hostRestore: HostPluginActivation.RestoreResult
    }

    private enum ChangeAction {
        case enable(hostUse: Bool)
        case disable
        case removeFromAccount

        var isEnable: Bool {
            if case .enable = self { return true }
            return false
        }

        var isHostUse: Bool {
            if case .enable(let hostUse) = self { return hostUse }
            return false
        }
    }

    private func beginChange(_ id: String, selection: PluginAccountSelection, action: ChangeAction) throws -> Change {
        let lease = try lock()
        defer { withExtendedLifetime(lease) {} }
        let library = try read(lease)
        let accounts = try model.store.pluginAccountIDs()
        let account = try selection.resolve(accounts: accounts, defaultAccount: model.defaultID)
        guard let runtime = model.runtime(account) else { throw PluginControlError.busy }
        guard let entry = library.plugins.first(where: { $0.id == id }) else { throw PluginControlError.pluginNotFound }
        guard entry.state == .installed else { throw PluginControlError.libraryBusy }
        if action.isHostUse {
            let manifest = try PluginArtifactStore.manifest(for: entry, in: model.store.paths)
            guard HostPluginActivation.canUse(manifest.http) else { throw PluginControlError.hostInterfaceUnavailable }
        }
        guard let permit = runtime.beginPluginEdit(id) else { throw PluginControlError.busy }
        do {
            var settings: AccountPluginSettings
            let missing: Bool
            switch AccountPluginSettings.read(account, in: model.store.paths) {
            case .available(let existing): (settings, missing) = (existing, false)
            case .missing: (settings, missing) = (AccountPluginSettings(), true)
            case .unreadable: throw PluginControlError.settingsUnreadable
            }
            guard runtime.mode == .fixedNode, runtime.config.proxy?.isPendingBinding != true,
                  runtime.activeBootNetworkOverride == nil else { throw PluginControlError.notAllowed }
            let credential: PluginCredential?
            switch action {
            case .enable:
                if runtime.vmState == .running, runtime.pluginDeviceAttached, runtime.plugins.supportsGuest == false {
                    throw PluginControlError.unsupported
                }
                let alreadyEnabled = settings.plugins[id]?.enabled == true
                guard alreadyEnabled || settings.plugins.values.filter(\.enabled).count < 32 else { throw PluginControlError.busy }
                // Persist the account instance before the credential, and commit intent last.
                if missing { try settings.write(account, in: model.store.paths) }
                credential = try PluginSecrets(paths: model.store.paths).create(account, plugin: id, instance: settings.accountInstanceUUID)
                settings.plugins[id] = .init(enabled: true)
                try settings.write(account, in: model.store.paths)
            case .disable:
                runtime.plugins.proxy.close(id)
                credential = nil
                if !missing, settings.plugins[id]?.enabled == true {
                    settings.plugins[id] = .init(enabled: false)
                    try settings.write(account, in: model.store.paths)
                }
            case .removeFromAccount:
                runtime.plugins.proxy.close(id)
                credential = nil
                if !missing, settings.plugins.removeValue(forKey: id) != nil {
                    try settings.write(account, in: model.store.paths)
                }
            }
            let initial = runtime.vmState
            runtime.plugins.configurationChanged()
            let hostRestore: HostPluginActivation.RestoreResult
            if action.isEnable {
                hostRestore = .success(nil)
            } else {
                let paths = model.store.paths
                let instance = missing ? nil : settings.accountInstanceUUID
                hostRestore = HostPluginActivation.automaticRestore {
                    try model.store.hostActivation.unuse(validating: { reference in
                        guard reference.accountInstanceUUID == instance,
                              let credential = try? PluginSecrets(paths: paths).load(account, plugin: id),
                              credential.accountInstanceUUID == reference.accountInstanceUUID,
                              credential.tokenVersion == reference.tokenVersion else { return nil }
                        return .init(port: credential.hostPort, token: credential.token)
                    }) {
                        $0.account == account && $0.pluginID == id
                    }
                }
            }
            return Change(runtime: runtime, owner: permit, credential: credential, initialState: initial, hostRestore: hostRestore)
        } catch {
            runtime.finishPluginEdit(permit)
            throw error
        }
    }

    struct Enabled {
        let account: AccountID
        let plugin: String
        let state: PluginPhase
        let port: UInt16
        let listening: Bool
    }

    private final class Attempt {
        let account: AccountID
        let plugin: String
        var request: Task<Data, Error>?

        init(_ account: AccountID, _ plugin: String) {
            self.account = account
            self.plugin = plugin
        }
    }

    private var testing: Attempt?

    func testing(_ id: String, in account: AccountID) -> Bool {
        testing?.account == account && testing?.plugin == id
    }

    func cancelUse() {
        guard let attempt = testing else { return }
        testing = nil
        attempt.request?.cancel()
        model.objectWillChange.send()
    }

    private func checkedEntry(_ id: String) throws -> PluginLibrary.Entry {
        let lease = try lock()
        defer { withExtendedLifetime(lease) {} }
        let library = try read(lease)
        guard let entry = library.plugins.first(where: { $0.id == id }) else { throw PluginControlError.pluginNotFound }
        guard entry.state == .installed else { throw PluginControlError.libraryBusy }
        let http = try PluginArtifactStore.manifest(for: entry, in: model.store.paths).http
        guard HostPluginActivation.canUse(http) else { throw PluginControlError.hostInterfaceUnavailable }
        guard http.methods.contains("GET"), http.pathPrefixes.contains(where: "/v1/models".hasPrefix),
              http.responseTypes.contains("application/json") else { throw PluginConnectionTest.Failure.unsupported }
        return entry
    }

    typealias UseResult = (account: AccountID, waitingForVM: Bool, replacedLoopback: String?, stashedKeys: [String],
                           modelAction: PluginHostActivation.ModelAction?)

    /// Shared by the checkbox and control socket. No locks or edit permits survive an await.
    func use(_ id: String, selection: PluginAccountSelection, replacingLoopback expected: String? = nil,
             connected: () -> Bool = { true }) async throws -> UseResult {
        typealias Failure = PluginConnectionTest.Failure
        let paths = model.store.paths
        let account = try selection.resolve(accounts: model.store.pluginAccountIDs(), defaultAccount: model.defaultID)
        guard !testing(id, in: account) else { throw PluginControlError.busy }
        cancelUse()
        let entry = try checkedEntry(id)
        guard let rt = model.runtime(account) else { throw PluginControlError.notFound }
        guard rt.mode == .fixedNode, rt.config.proxy?.isPendingBinding != true,
              rt.activeBootNetworkOverride == nil else { throw PluginControlError.notAllowed }
        guard rt.vmState == .running else { throw Failure.stopped }
        let attempt = Attempt(account, id)
        testing = attempt
        model.objectWillChange.send()
        defer { if testing === attempt { cancelUse() } }
        let boot = rt.readyVM
        let generation = rt.netGeneration
        let attachment = rt.plugins.attachment
        var edit = rt.plugins.editRevision
        let deadline = ContinuousClock.now + .seconds(50)
        func checkRuntime() throws {
            try Task.checkCancellation()
            guard testing === attempt, connected(), !model.isQuitting else { throw CancellationError() }
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            guard rt.vmState == .running else { throw Failure.stopped }
            guard rt.netConnected, !rt.pluginNetworkPaused, rt.netGate.forwardingIsCurrent(generation) else { throw Failure.offline }
            guard rt.bootedMode == .fixedNode, rt.pluginDeviceAttached, rt.guest.isConnected else { throw Failure.inactive }
            guard model.runtime(account) === rt, rt.readyVM == boot, rt.plugins.attachment == attachment,
                  rt.plugins.editRevision == edit,
                  rt.activeBootNetworkOverride == nil, !rt.pluginAdmissionClosed, rt.operation == nil,
                  rt.pluginBeingEdited == nil, library?.plugins.contains(entry) == true else { throw Failure.changed }
        }
        // Only retry lock acquisition. Every attempt rechecks admission, and the paid
        // request is never inside this closure. No lease is held across the sleep.
        func withAvailableLocks<T>(_ body: () throws -> T) async throws -> T {
            let until = min(deadline, ContinuousClock.now + .seconds(2))
            while true {
                try checkRuntime()
                do { return try body() }
                catch {
                    guard (error as? PluginHostActivation.Failure) == .busy || (error as? PluginControlError) == .libraryBusy,
                          ContinuousClock.now < until else { throw error }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        let activation = model.store.hostActivation
        func lookup(_ reference: PluginHostActivation.Reference) -> PluginHostActivation.Endpoint? {
            guard library?.plugins.contains(where: { $0.id == reference.pluginID && $0.state == .installed }) == true
            else { return nil }
            return HostPluginActivation.endpoint(for: reference, in: paths)
        }
        do {
            let proof = try await withAvailableLocks {
                try activation.prepareUse(lookup: lookup, replacingLoopback: expected)
            }
            let initial = AccountPluginSettings.read(account, in: paths)
            if case .available(let settings) = initial, settings.plugins[id]?.enabled == true {
                if proof.active?.account == account, proof.active?.pluginID == id {
                    return (account, false, nil, [], nil)
                }
            } else {
                let change = try beginChange(id, selection: selection, action: .enable(hostUse: true))
                rt.finishPluginEdit(change.owner)
                edit = rt.plugins.editRevision
            }
            let intent = AccountPluginSettings.read(account, in: paths)
            guard case .available(let config) = intent, config.plugins[id]?.enabled == true,
                  let credential = try PluginSecrets(paths: paths).load(account, plugin: id),
                  credential.accountInstanceUUID == config.accountInstanceUUID else { throw Failure.inactive }
            let proxy = rt.plugins.proxy
            let readyBy = ContinuousClock.now + .seconds(30)
            while rt.plugins.runtimeAvailability(entry) != .forwarding {
                try checkRuntime()
                guard rt.plugins.projection(entry).phase == .starting, ContinuousClock.now < readyBy else {
                    throw Failure.inactive
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard let revision = proxy.revision(for: credential) else { throw Failure.inactive }
            let probe = PluginConnectionTest(credential: credential, proxy: proxy, revision: revision)
            func validate() throws {
                try checkRuntime()
                guard rt.plugins.runtimeAvailability(entry) == .forwarding,
                      AccountPluginSettings.read(account, in: paths) == intent,
                      try PluginSecrets(paths: paths).load(account, plugin: id) == credential,
                      proxy.revision(for: credential) == revision else { throw Failure.changed }
            }
            func request(_ modelID: String?, seconds: Int) async throws -> Data {
                try await withAvailableLocks {
                    try validate()
                    guard try checkedEntry(id) == entry else { throw Failure.changed }
                    try activation.check(proof)
                }
                let until = min(deadline, ContinuousClock.now + .seconds(seconds))
                let task = Task { try await probe.request(model: modelID, deadline: until) }
                attempt.request = task
                do {
                    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                } catch {
                    try validate()
                    throw error
                }
            }
            let modelID = try PluginConnectionTest.chooseModel(await request(nil, seconds: 5), preference: proof.preference)
            try PluginConnectionTest.verifyAnswer(await request(modelID, seconds: 15))

            // The main actor serializes account edits. Taking an edit permit here would revoke
            // the very route just tested. Keep the library lease through the atomic rename.
            return try await withAvailableLocks {
                let lease = try lock()
                defer { withExtendedLifetime(lease) {} }
                guard try read(lease).plugins.contains(entry),
                      try selection.resolve(accounts: model.store.pluginAccountIDs(), defaultAccount: model.defaultID) == account
                else { throw Failure.changed }
                try validate()
                let reference = PluginHostActivation.Reference(account: account, accountInstanceUUID: config.accountInstanceUUID,
                                                               pluginID: id, tokenVersion: credential.tokenVersion)
                let result = try activation.use(reference, endpoint: .init(port: credential.hostPort, token: credential.token),
                                                lookup: lookup, replacingLoopback: expected,
                                                verified: (proof, modelID), validate: validate)
                return (account, false, result.replacedLoopback, result.stashedKeys, proof.preference.action(for: modelID))
            }
        } catch let reason as PluginHostActivation.Failure {
            let port = try? PluginSecrets(paths: paths).load(account, plugin: id)?.hostPort
            throw HostPluginActivation.UseFailure(reason: reason, port: port, plugin: id, account: account)
        }
    }

    func unuse(if matches: (PluginHostActivation.Reference) -> Bool = { _ in true }) throws -> PluginHostActivation.Restoration? {
        cancelUse()
        return try model.store.hostActivation.unuse(if: matches)
    }

    func enable(_ id: String, selection: PluginAccountSelection) async throws -> Enabled {
        let change = try beginChange(id, selection: selection, action: .enable(hostUse: false))
        let runtime = change.runtime
        runtime.finishPluginEdit(change.owner)
        guard let credential = change.credential else { throw PluginControlError.writeFailed }
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while true {
            try Task.checkCancellation()
            guard !model.isQuitting, model.runtime(runtime.id) === runtime else { throw PluginControlError.busy }
            guard let entry = library?.plugins.first(where: { $0.id == id }) else { throw PluginControlError.pluginNotFound }
            let projected = runtime.plugins.projection(entry)
            if let phase = try Self.enableState(vm: runtime.vmState, projected: projected.phase, expired: .now >= deadline) {
                return .init(account: runtime.id, plugin: id, state: phase, port: credential.hostPort,
                             listening: projected.listening)
            }
            try await ContinuousClock().sleep(until: min(deadline, .now.advanced(by: .milliseconds(100))))
        }
    }

    static func enableState(vm: AccountRuntime.VMState, projected: PluginPhase, expired: Bool) throws -> PluginPhase? {
        if vm == .stopped || vm == .stopping { return .waitingVM }
        if projected != .starting { return projected }
        if expired { throw PluginControlError.timeout }
        return nil
    }

    static func disableTimeout(vm: AccountRuntime.VMState) -> Duration {
        .seconds(vm == .running ? 10 : 30)
    }

    private struct HostRestoreFailure: Error {}

    func disable(_ id: String, selection: PluginAccountSelection) async throws
        -> (account: AccountID, hostRestore: HostPluginActivation.RestoreResult) {
        let change = try beginChange(id, selection: selection, action: .disable)
        defer { change.runtime.finishPluginEdit(change.owner) }
        try await change.runtime.plugins.proveStopped(id, owner: change.owner,
                                                      timeout: Self.disableTimeout(vm: change.initialState))
        if case .failure = change.hostRestore { throw HostRestoreFailure() }
        return (change.runtime.id, change.hostRestore)
    }

    /// Removes the extension key from a single account's `plugins.json` without deleting tokens,
    /// ports, guest data, other accounts' settings, or the shared host artifact.
    func remove(_ id: String, from selection: PluginAccountSelection) async throws
        -> (account: AccountID, hostRestore: HostPluginActivation.RestoreResult) {
        let change = try beginChange(id, selection: selection, action: .removeFromAccount)
        model.serviceRemoved(id, from: change.runtime)
        defer { change.runtime.finishPluginEdit(change.owner) }
        try await change.runtime.plugins.proveStopped(id, owner: change.owner,
                                                      timeout: Self.disableTimeout(vm: change.initialState))
        if case .failure = change.hostRestore { throw HostRestoreFailure() }
        return (change.runtime.id, change.hostRestore)
    }

    /// The library's removing marker is the durable freeze. The artifact stays available until
    /// every running account has provided a stop proof, independently of settings readability.
    @discardableResult
    func remove(_ id: String) async throws -> [AccountID] {
        try await remove(id, recovering: false)
    }

    private func remove(_ id: String, recovering: Bool) async throws -> [AccountID] {
        let lease = try lock()
        defer { if !model.isQuitting { _ = try? read(lease) } }
        var library = try read(lease)
        guard let index = library.plugins.firstIndex(where: { $0.id == id }) else { throw PluginControlError.pluginNotFound }
        if recovering, library.plugins[index].pendingAccounts?.isEmpty != false { return [] }
        if library.plugins[index].state == .installed {
            library.plugins[index].state = .removing
            try artifacts.writeLibrary(library, in: lease.directory)
            publish(library)
        }
        if var rollback = try? PluginRollbackStore.read(lease),
           let record = rollback.entries.removeValue(forKey: id) {
            try rollback.write(lease)
            if record.previous.id == id && !library.plugins.contains(where: { $0.sha256 == record.previous.sha256 }) {
                try? artifacts.discardArtifact(record.previous, in: lease.directory)
            }
        }
        _ = HostPluginActivation.automaticRestore {
            try model.store.hostActivation.unuse { $0.pluginID == id }
        }
        // A non-nil pending list is written only after every account has been proven stopped
        // for this extension. Its removing state freezes re-enabling until cleanup completes.
        let previousPending = library.plugins[index].pendingAccounts
        let accounts = try previousPending ?? model.store.pluginAccountIDs()
        var pending: [AccountID] = []
        for account in accounts {
            try Task.checkCancellation()
            guard !model.isQuitting else { throw PluginControlError.busy }
            if previousPending != nil, AccountPluginSettings.read(account, in: model.store.paths) == .unreadable {
                pending.append(account)
                continue
            }
            do {
                if try await !cleanRemoval(id, account: account, proveStopped: previousPending == nil) { pending.append(account) }
            } catch PluginControlError.busy where previousPending != nil {
                pending.append(account)
            }
        }
        try Task.checkCancellation()
        guard !model.isQuitting else { throw PluginControlError.busy }
        try Self.finishRemoval(in: &library, at: index, pending: pending, artifacts: artifacts, lease: lease)
        publish(library)
        return pending
    }

    private func cleanRemoval(_ plugin: String, account: AccountID, proveStopped: Bool) async throws -> Bool {
        guard let runtime = model.runtime(account) else {
            return try model.store.cleanUninstalledPlugin(plugin, account: account, owner: nil)
        }
        guard let permit = runtime.beginPluginEdit(plugin) else { throw PluginControlError.busy }
        defer { runtime.finishPluginEdit(permit) }
        if proveStopped, runtime.vmState != .stopped {
            try await runtime.plugins.proveStopped(plugin, owner: permit, timeout: .seconds(30))
        }
        let cleaned = try model.store.cleanUninstalledPlugin(plugin, account: account, owner: permit)
        if cleaned {
            model.serviceRemoved(plugin, from: runtime)
            runtime.plugins.refreshListeners()
        }
        return cleaned
    }

    private static func finishRemoval(in library: inout PluginLibrary, at index: Int, pending: [AccountID],
                                      artifacts: PluginArtifactStore, lease: PluginArtifactStore.LibraryLease) throws {
        if library.plugins[index].pendingAccounts != pending {
            library.plugins[index].pendingAccounts = pending
            try artifacts.writeLibrary(library, in: lease.directory)
        }
        let entry = library.plugins[index]
        if !library.plugins.contains(where: { $0.id != entry.id && $0.sha256 == entry.sha256 }) {
            try artifacts.discardArtifact(entry, in: lease.directory)
        }
        if pending.isEmpty {
            library.plugins.remove(at: index)
            try artifacts.writeLibrary(library, in: lease.directory)
        }
    }

    /// Called under the instance lock before loading any runtimes or accepting requests.
    static func recoverAtLaunch(store: AccountStore, failures: inout [Error]) {
        let artifacts = PluginArtifactStore(paths: store.paths)
        do {
            let lease = try artifacts.tryLibraryLock()
            defer { withExtendedLifetime(lease) {} }
            do { try store.sweepOrphanPluginCredentials() }
            catch { failures.append(PluginControlError.writeFailed) }
            _ = try? PluginArtifactStore.prepareShare(in: store.paths)
            var library = try artifacts.readLibrary(in: lease.directory)
            store.pluginLibrary = library
            // No reliable list of predecessors means no sweeping on this launch.
            if let protected = try? PluginRollbackStore.protectedArtifacts(for: library, paths: store.paths, lease: lease) {
                do { try artifacts.discardOrphanArtifacts(referencedBy: library, protectedSHA256: protected, lease: lease) }
                catch { failures.append(PluginControlError.writeFailed) }
            }
            let accounts = try store.pluginAccountIDs()
            for id in library.plugins.filter({ $0.state == .removing }).map(\.id).sorted() {
                guard let index = library.plugins.firstIndex(where: { $0.id == id }) else { continue }
                do {
                    let pending = try (library.plugins[index].pendingAccounts ?? accounts)
                        .filter { try !store.cleanUninstalledPlugin(id, account: $0, owner: nil) }
                    try finishRemoval(in: &library, at: index, pending: pending, artifacts: artifacts, lease: lease)
                    store.pluginLibrary = library
                } catch {
                    failures.append(PluginControlError.writeFailed)
                    library = try artifacts.readLibrary(in: lease.directory)
                    store.pluginLibrary = library
                }
            }
        } catch {
            // An unreadable library has its own overview projection. Ordinary accounts still load.
            store.pluginLibrary = nil
        }
        if case .failure(let failure) = HostPluginActivation.automaticRestore({
            try store.hostActivation.unuseInvalid { reference in
                guard let library = store.pluginLibrary else { throw PluginControlError.settingsUnreadable }
                guard library.plugins.contains(where: { $0.id == reference.pluginID && $0.state == .installed }) else { return nil }
                return try HostPluginActivation.checkedEndpoint(for: reference, in: store.paths)
            }
        }) { failures.append(failure) }
    }

    /// Only pending removals need periodic local reconciliation. A repaired or removed account
    /// can unblock the durable marker without requiring another explicit remove request.
    func startRemovalRecovery() {
        guard recoveryTask == nil, !model.isQuitting,
              library?.plugins.contains(where: { $0.pendingAccounts?.isEmpty == false }) == true else { return }
        recoveryTask = Task { [weak self, weak model = self.model] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
                guard let self, let model, !model.isQuitting,
                      self.library?.plugins.contains(where: { $0.pendingAccounts?.isEmpty == false }) == true else { break }
                await self.resumePendingRemovals()
            }
            self?.recoveryTask = nil
        }
    }

    func cancelRecovery() {
        cancelUse()
        recoveryTask?.cancel()
        iconPrefetchTask?.cancel()
        startupIndexRefreshTask?.cancel()
    }

    func resumePendingRemovals() async {
        guard let library else { return }
        for entry in library.plugins {
            guard !Task.isCancelled, !model.isQuitting else { return }
            guard let pending = entry.pendingAccounts, pending.contains(where: {
                AccountPluginSettings.read($0, in: model.store.paths) != .unreadable
            }) else { continue }
            _ = try? await remove(entry.id, recovering: true)
        }
    }

    static func errorCode(_ error: Error) -> PluginControlError {
        if let problem = error as? PluginConnectionTest.Failure {
            if case .timeout = problem { return .timeout }
            return .testFailed
        }
        if error is CancellationError { return .cancelled }
        if let control = error as? PluginControlError { return control }
        if let store = error as? PluginStoreError {
            switch store {
            case .pluginNotFound: return .pluginNotFound
            case .pluginBusy, .alreadyInstalled: return .libraryBusy
            case .settingsUnreadable: return .settingsUnreadable
            case .pluginInvalid, .invalidDownload: return .invalid
            default: return .writeFailed
            }
        }
        return .writeFailed
    }

    static func errorMessage(_ error: Error) -> String {
        if let problem = error as? PluginConnectionTest.Failure { return problem.message }
        if error is HostRestoreFailure {
            return "扩展已停止，原设置未恢复。请检查本机 Claude Code 设置。"
        }
        if let issue = error as? HostPluginActivation.UseFailure { return issue.message }
        if let issue = error as? PluginHostActivation.Failure { return issue.description }
        switch errorCode(error) {
        case .pluginNotFound: return "扩展未安装"
        case .invalid: return "扩展文件无效"
        case .libraryBusy: return "扩展正在安装或移除"
        case .unsupported: return "这个环境建得较早，暂时用不了扩展"
        case .notAllowed: return "此扩展需要独立网络"
        case .testFailed: return "扩展接入测试失败"
        case .cancelled: return "已取消测试"
        case .hostInterfaceUnavailable: return "此扩展不提供 Claude Code 接口"
        case .settingsUnreadable: return "无法读取扩展或其设置"
        case .portInUse: return "扩展端口已被占用"
        case .accountAmbiguous: return "请指定环境"
        case .notFound: return "环境不存在"
        case .busy: return "环境忙或扩展仍在停止，请稍后重试"
        case .timeout: return "等待扩展响应超时"
        case .writeFailed: return "无法保存扩展状态"
        }
    }
}

extension PluginManager {
    enum UpdateFailure: Error, Equatable {
        case retainedOldVersion
        case cancelledUnconfirmed
        case accountBusy
        case activeHostInterfaceUnavailable
        case trialNeedsEnvironment
        case trialUnsupported(String)
        case trialUnconfirmed(String)
        case trialFailed(String)
        case rollbackUnavailable
    }

    func isRunning(_ id: String) -> Bool {
        guard let entry = library?.plugins.first(where: { $0.id == id }) else { return false }
        return model.runtimes.contains { $0.plugins.projection(entry).phase == .running }
    }

    private struct TrialTarget: Equatable {
        let account: AccountID
        let runtime: ObjectIdentifier
        let vm: UUID
        let attachment: UUID
        let connection: Int
        let bootID: String
    }

    private func trialTargets(_ id: String, rechecking: Bool = false) throws -> [TrialTarget] {
        try model.runtimes.sorted { $0.id < $1.id }.compactMap { rt in
            guard rt.vmState != .stopped else { return nil }
            switch AccountPluginSettings.read(rt.id, in: model.store.paths) {
            case .unreadable: throw PluginControlError.settingsUnreadable
            case .available(let settings) where settings.plugins[id] != nil: break
            case .available, .missing: return nil
            }
            guard rt.vmState == .running, rt.operation == nil, rt.pluginEdit == nil,
                  rt.guest.isConnected, let vm = rt.readyVM else { throw UpdateFailure.trialUnconfirmed(rt.config.displayName) }
            switch rt.plugins.trialReadiness {
            case .ready(let boot):
                return TrialTarget(account: rt.id, runtime: ObjectIdentifier(rt), vm: vm,
                                   attachment: rt.plugins.attachment, connection: rt.guest.connectionGeneration,
                                   bootID: boot)
            case .unsupported where !rechecking:
                throw UpdateFailure.trialUnsupported(rt.config.displayName)
            case .unsupported, .unconfirmed:
                // Losing a previously advertised capability invalidates this attempt.
                throw UpdateFailure.trialUnconfirmed(rt.config.displayName)
            }
        }
    }

    // Only Magpie has an empty-home health contract. Keep every existing route live
    // until every installed, powered-on account has checked the exact staged tree.
    private func checkStagedMagpie(_ entry: PluginLibrary.Entry) async throws {
        for rt in model.runtimes where rt.vmState == .running {
            try await rt.plugins.refreshIdleTrialProbe(for: entry.id)
            try Task.checkCancellation()
        }
        let targets = try trialTargets(entry.id)
        if targets.isEmpty {
            // Include stopped and config-blocked accounts that have no loaded runtime.
            for id in try model.store.pluginAccountIDs() {
                switch AccountPluginSettings.read(id, in: model.store.paths) {
                case .unreadable: throw PluginControlError.settingsUnreadable
                case .available(let settings) where settings.plugins[entry.id] != nil:
                    throw UpdateFailure.trialNeedsEnvironment
                case .available, .missing: continue
                }
            }
            return
        }
        let item = GuestPluginProtocol.Item(id: entry.id, version: entry.version, sha256: entry.sha256,
                                            treeSHA256: entry.treeSHA256, entry: entry.entry, enabled: true)
        func name(_ target: TrialTarget) -> String {
            model.runtime(target.account)?.config.displayName ?? target.account.rawValue
        }
        func confirmTargets() throws {
            let current = try trialTargets(entry.id, rechecking: true)
            if let changed = targets.first(where: { !current.contains($0) }) ?? current.first(where: { !targets.contains($0) }) {
                throw UpdateFailure.trialUnconfirmed(name(changed))
            }
        }
        for target in targets {
            try Task.checkCancellation()
            try confirmTargets()
            guard !model.isQuitting, let rt = model.runtime(target.account),
                  let permit = rt.beginPluginTrial() else {
                throw UpdateFailure.trialUnconfirmed(name(target))
            }
            let request = GuestPluginProtocol.Trial(bootID: target.bootID, item: item)
            // Do not discard the response on cancellation. The guest owns bounded cleanup.
            let reply = await Task { @MainActor in
                try? await rt.guest.sendAsync(.pluginTrial(request), timeout: 45)
            }.value
            rt.finishPluginEdit(permit)
            try confirmTargets()
            guard !model.isQuitting, let reply, let healthy = request.result(reply) else {
                throw UpdateFailure.trialUnconfirmed(name(target))
            }
            try Task.checkCancellation()
            guard healthy else { throw UpdateFailure.trialFailed(name(target)) }
        }
    }

    @discardableResult
    func update(_ id: String, from index: PluginIndex, appVersion: String,
                confirmed: LocalReplacement? = nil, stopTimeout: Duration = .seconds(30), onStaged: () -> Void = {}) async throws -> PluginLibrary.Entry {
        // Keep the same lease across staging, stop proofs, commit and cleanup. Another library
        // writer cannot remove the target or take an account permit between these phases.
        let lease = try lock()
        defer { withExtendedLifetime(lease) {} }
        let original = try read(lease)
        guard let offset = original.plugins.firstIndex(where: { $0.id == id }) else {
            if confirmed != nil { throw PluginStoreError.indexUpdated }
            throw PluginControlError.pluginNotFound
        }
        let previous = original.plugins[offset]
        let replacement = try await artifacts.stageOfficialUpdate(replacing: previous, from: index,
                                                                  appVersion: appVersion, lease: lease, confirmed: confirmed)
        return try await replace(original, at: offset, with: replacement, lease: lease, stopTimeout: stopTimeout,
                                 rollback: nil, onStaged: onStaged)
    }

    func hasFailedInstance(_ entry: PluginLibrary.Entry) -> Bool {
        model.runtimes.contains { $0.plugins.runtimeAvailability(entry) == .failed }
    }

    // Verify once on entering a failed state, never hash the package in a SwiftUI body.
    func rollbackEntry(for id: String) async -> PluginRollbackStore.Record? {
        try? await artifacts.rollbackEntry(for: id)
    }

    @discardableResult
    func rollback(_ id: String, confirmed: PluginRollbackStore.Record? = nil,
                  stopTimeout: Duration = .seconds(30)) async throws -> PluginLibrary.Entry {
        let lease = try lock()
        defer { withExtendedLifetime(lease) {} }
        let original = try read(lease)
        guard let offset = original.plugins.firstIndex(where: { $0.id == id }),
              var rollback = try? PluginRollbackStore.read(lease),
              let record = try rollback.validated(original.plugins[offset], paths: model.store.paths, lease: lease),
              confirmed == nil || confirmed == record else { throw UpdateFailure.rollbackUnavailable }
        rollback.entries[id] = nil
        return try await replace(original, at: offset, with: record.previous, lease: lease, stopTimeout: stopTimeout,
                                 rollback: rollback, onStaged: {})
    }

    private func replace(_ original: PluginLibrary, at offset: Int, with replacement: PluginLibrary.Entry,
                         lease: PluginArtifactStore.LibraryLease, stopTimeout: Duration,
                         rollback: PluginRollbackStore?, onStaged: () -> Void) async throws -> PluginLibrary.Entry {
        let previous = original.plugins[offset]
        let id = previous.id
        var permits: [(AccountRuntime, AccountTxn.Permit)] = []
        func releasePermits() {
            for (runtime, permit) in permits.reversed() { runtime.finishPluginEdit(permit) }
            permits.removeAll()
        }
        var discardReplacement = rollback == nil
        defer {
            releasePermits()
            if discardReplacement, !original.plugins.contains(where: { $0.sha256 == replacement.sha256 }) {
                try? artifacts.discardArtifact(replacement, in: lease.directory)
            }
        }
        // Never overwrite another service's recovery record on an inconclusive read.
        guard let before = try? PluginRollbackStore.read(lease) else { throw UpdateFailure.retainedOldVersion }
        // Host use acquires this same library lease and commits synchronously on the main actor.
        // Reject an incompatible replacement before stopping the old version or modifying settings.
        if try model.store.hostActivation.hasRecordedUse(of: id) {
            let manifest = try PluginArtifactStore.manifest(for: replacement, in: model.store.paths)
            guard HostPluginActivation.canUse(manifest.http) else { throw UpdateFailure.activeHostInterfaceUnavailable }
        }
        onStaged()
        try Task.checkCancellation()
        if rollback == nil, id == "magpie" {
            activeTrialID = id
            defer { activeTrialID = nil }
            try await checkStagedMagpie(replacement)
            try Task.checkCancellation()
        }

        for runtime in model.runtimes.sorted(by: { $0.id < $1.id }) {
            guard !model.isQuitting, let permit = runtime.beginPluginEdit(id) else { throw UpdateFailure.accountBusy }
            permits.append((runtime, permit))
        }
        var stopping: [(plugins: AccountPlugins, wasEnabled: Bool)] = []
        do {
            for (runtime, permit) in permits where runtime.vmState != .stopped {
                let enabled: Bool
                switch AccountPluginSettings.read(runtime.id, in: model.store.paths) {
                case .unreadable: throw PluginControlError.settingsUnreadable
                case .available(let settings): enabled = settings.plugins[id]?.enabled == true
                case .missing: enabled = false
                }
                guard enabled || runtime.plugins.mayHaveStarted.contains(id) else { continue }
                try Task.checkCancellation()
                stopping.append((runtime.plugins, enabled))
                try await runtime.plugins.proveStopped(id, owner: permit, timeout: stopTimeout)
            }
            try Task.checkCancellation()
            guard !model.isQuitting else { throw PluginControlError.busy }
        } catch is CancellationError where Task.isCancelled {
            let checks = stopping.compactMap { $0.plugins.recoveryAfterCancelledStop(of: previous, wasEnabled: $0.wasEnabled) }
            releasePermits()
            // Observe the regular reconciliation independently of the cancelled task.
            // A slow guest can still recover after we return the advisory.
            let restored = await Task { @MainActor in
                let deadline = ContinuousClock.now + .seconds(2)
                while !checks.allSatisfy({ $0() }) {
                    guard ContinuousClock.now < deadline else { return false }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                return true
            }.value
            guard restored else { throw UpdateFailure.cancelledUnconfirmed }
            throw CancellationError()
        } catch { throw UpdateFailure.retainedOldVersion }

        var updated = original
        updated.plugins[offset] = replacement
        var after = rollback ?? before
        if rollback == nil {
            after.entries[id] = .init(replacedSHA256: replacement.sha256, previous: previous,
                                      updatedAt: PluginIndex.timestamp(Date()))
        }
        do {
            // An update must never publish an unprotected replacement. On rollback keep
            // the old record until the restored library is durable, as for removal.
            if rollback == nil { try after.write(lease) }
            try artifacts.writeLibrary(updated, in: lease.directory)
            if rollback != nil { try after.write(lease) }
            discardReplacement = false
        } catch {
            // A directory sync may fail after the rename. Restore the prior sidecar only
            // once the original library is confirmed, otherwise keep the recovery pair.
            let persisted = try? artifacts.readLibrary(in: lease.directory)
            if persisted == original ||
                (persisted == updated && (try? artifacts.writeLibrary(original, in: lease.directory)) != nil) {
                try? before.write(lease)
                throw UpdateFailure.retainedOldVersion
            }
            discardReplacement = false
            // Neither rename is known durable. Leave both trees for an explicit reload or launch.
            publish(nil)
            throw PluginStoreError.settingsUnreadable
        }

        // Releasing permits can queue reconciliation. Publish the new library in this same
        // main-actor turn so those tasks and the refreshed listeners use the new manifest.
        releasePermits()
        publish(updated)
        let obsolete = rollback == nil ? before.entries[id]?.previous : previous
        if let obsolete, obsolete.id == id, !updated.plugins.contains(where: { $0.sha256 == obsolete.sha256 }),
           !after.entries.values.contains(where: { $0.previous.sha256 == obsolete.sha256 }) {
            try? artifacts.discardArtifact(obsolete, in: lease.directory)
        }
        return replacement
    }
}

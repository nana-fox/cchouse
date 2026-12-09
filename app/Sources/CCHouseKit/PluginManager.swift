import CCHCore
import Foundation

/// App entry points shared by ControlServer and the extension UI. Lock order is library lease,
/// account permit (one account at a time in ID order), then its revocation domain.
@MainActor
final class PluginManager {
    private unowned let model: AppModel
    private let artifacts: PluginArtifactStore
    private var recoveryTask: Task<Void, Never>?

    init(model: AppModel) {
        self.model = model
        artifacts = PluginArtifactStore(paths: model.store.paths)
    }

    var library: PluginLibrary? { model.store.pluginLibrary }

    private func publish(_ library: PluginLibrary?) {
        guard model.store.pluginLibrary != library else { return }
        model.store.pluginLibrary = library
        for runtime in model.runtimes { runtime.plugins.configurationChanged() }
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
        let lease = try lock()
        defer { withExtendedLifetime(lease) {} }
        let library = try read(lease)
        let runtimes = model.runtimes.sorted { $0.id < $1.id }
        for runtime in runtimes { runtime.plugins.refreshListeners() }
        return library.plugins.sorted { $0.id < $1.id }.map { entry in
            PluginSummary(id: entry.id, name: entry.name, version: entry.version,
                          source: entry.source == .official ? .official : .local,
                          state: entry.state == .installed ? .installed : .removing,
                          accounts: runtimes.map {
                              let projection = $0.plugins.projection(entry)
                              return PluginAccountSummary(account: $0.id, enabled: projection.enabled, state: projection.phase)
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
        let entry: PluginLibrary.Entry
        let owner: AccountTxn.Permit
        let credential: PluginCredential?
        let initialState: AccountRuntime.VMState
    }

    private func beginChange(_ id: String, selection: PluginAccountSelection, enabled: Bool) throws -> Change {
        let lease = try lock()
        defer { withExtendedLifetime(lease) {} }
        let library = try read(lease)
        let accounts = try model.store.pluginAccountIDs()
        let account = try selection.resolve(accounts: accounts, defaultAccount: model.defaultID)
        guard let runtime = model.runtime(account) else { throw PluginControlError.busy }
        guard let entry = library.plugins.first(where: { $0.id == id }) else { throw PluginControlError.pluginNotFound }
        guard entry.state == .installed else { throw PluginControlError.libraryBusy }
        guard let permit = runtime.beginOperation(.configurePlugin) else { throw PluginControlError.busy }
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
            if enabled {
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
            } else {
                runtime.plugins.proxy.close(id)
                credential = nil
                if !missing {
                    settings.plugins[id] = .init(enabled: false)
                    try settings.write(account, in: model.store.paths)
                }
            }
            let initial = runtime.vmState
            runtime.plugins.configurationChanged()
            return Change(runtime: runtime, entry: entry, owner: permit, credential: credential, initialState: initial)
        } catch {
            runtime.finishOperation(permit)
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

    func enable(_ id: String, selection: PluginAccountSelection) async throws -> Enabled {
        let change = try beginChange(id, selection: selection, enabled: true)
        let runtime = change.runtime
        runtime.finishOperation(change.owner)
        guard let credential = change.credential else { throw PluginControlError.writeFailed }
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while true {
            try Task.checkCancellation()
            guard !model.isQuitting, model.runtime(runtime.id) === runtime else { throw PluginControlError.busy }
            guard let entry = library?.plugins.first(where: { $0.id == id }) else { throw PluginControlError.pluginNotFound }
            let projected = runtime.plugins.projection(entry)
            let phase: PluginPhase = runtime.vmState == .stopping ? .waitingVM : projected.phase
            if phase != .starting {
                return .init(account: runtime.id, plugin: id, state: phase, port: credential.hostPort,
                             listening: projected.listening)
            }
            guard .now < deadline else { throw PluginControlError.timeout }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func disable(_ id: String, selection: PluginAccountSelection) async throws -> AccountID {
        let change = try beginChange(id, selection: selection, enabled: false)
        defer { change.runtime.finishOperation(change.owner) }
        let timeout: Duration = .seconds(change.initialState == .running ? 10 : 30)
        try await change.runtime.plugins.proveStopped(id, owner: change.owner, timeout: timeout)
        return change.runtime.id
    }

    /// The library's removing marker is the durable freeze. The artifact stays available until
    /// every running account has provided a stop proof, independently of settings readability.
    @discardableResult
    func remove(_ id: String) async throws -> Bool {
        let lease = try lock()
        defer { if !model.isQuitting { _ = try? read(lease) } }
        var library = try read(lease)
        guard let index = library.plugins.firstIndex(where: { $0.id == id }) else { throw PluginControlError.pluginNotFound }
        if library.plugins[index].state == .installed {
            library.plugins[index].state = .removing
            try artifacts.writeLibrary(library, in: lease.directory)
            publish(library)
        }
        var pending: [AccountID] = []
        for account in try model.store.pluginAccountIDs() {
            try Task.checkCancellation()
            guard !model.isQuitting else { throw PluginControlError.busy }
            let cleaned: Bool
            if let runtime = model.runtime(account) {
                guard let permit = runtime.beginOperation(.configurePlugin) else { throw PluginControlError.busy }
                defer { runtime.finishOperation(permit) }
                try await runtime.plugins.proveStopped(id, owner: permit, timeout: .seconds(30))
                cleaned = try model.store.cleanUninstalledPlugin(id, account: account, owner: permit)
            } else {
                cleaned = try model.store.cleanUninstalledPlugin(id, account: account, owner: nil)
            }
            if !cleaned { pending.append(account) }
        }
        try Task.checkCancellation()
        guard !model.isQuitting else { throw PluginControlError.busy }
        try Self.finishRemoval(in: &library, at: index, pending: pending, artifacts: artifacts, lease: lease)
        publish(library)
        return pending.isEmpty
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
            let accounts = try store.pluginAccountIDs()
            for id in library.plugins.filter({ $0.state == .removing }).map(\.id).sorted() {
                guard let index = library.plugins.firstIndex(where: { $0.id == id }) else { continue }
                do {
                    let pending = try accounts.filter { try !store.cleanUninstalledPlugin(id, account: $0, owner: nil) }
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
    }

    /// Only pending removals need periodic local reconciliation. A repaired or removed account
    /// can unblock the durable marker without requiring another explicit remove request.
    func startRemovalRecovery() {
        guard recoveryTask == nil, !model.isQuitting,
              library?.plugins.contains(where: { $0.state == .removing }) == true else { return }
        recoveryTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
                guard let self, !self.model.isQuitting, let library = self.library,
                      library.plugins.contains(where: { $0.state == .removing }) else { break }
                await self.resumePendingRemovals(library)
            }
            self?.recoveryTask = nil
        }
    }

    func cancelRecovery() { recoveryTask?.cancel() }

    private func resumePendingRemovals(_ library: PluginLibrary) async {
        for entry in library.plugins where entry.state == .removing {
            guard !Task.isCancelled, !model.isQuitting else { return }
            let pending = entry.pendingAccounts ?? []
            if !pending.isEmpty,
               pending.allSatisfy({ AccountPluginSettings.read($0, in: model.store.paths) == .unreadable }) { continue }
            _ = try? await remove(entry.id)
        }
    }

    static func errorCode(_ error: Error) -> PluginControlError {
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
        switch errorCode(error) {
        case .pluginNotFound: return "扩展未安装"
        case .invalid: return "扩展制品无效"
        case .libraryBusy: return "扩展正在安装或移除"
        case .unsupported: return "此账号环境暂不支持扩展"
        case .notAllowed: return "此账号的网络模式无法运行扩展"
        case .settingsUnreadable: return "扩展设置或扩展库无法读取"
        case .portInUse: return "扩展端口已被占用"
        case .accountAmbiguous: return "请指定账号"
        case .notFound: return "账号不存在"
        case .busy: return "账号正在执行其他操作或扩展尚未停净"
        case .timeout: return "等待扩展响应超时"
        case .writeFailed: return "无法保存扩展状态"
        }
    }
}

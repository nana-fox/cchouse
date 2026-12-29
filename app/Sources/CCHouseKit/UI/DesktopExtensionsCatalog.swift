import CCHCore
import Combine
import Foundation
import SwiftUI

/// The application group has its own request and notice lifecycle. The signed catalog
/// and package mutations remain owned by the desktop backend.
@MainActor
final class DesktopExtensionsCatalog: ObservableObject {
    @Published private(set) var listing: ExtensionsSheetSpec.Listing = .loading
    @Published private(set) var progress: DesktopArtifactStore.DownloadProgress?
    @Published private(set) var removing = false
    @Published private(set) var notice: ExtensionsSheetNotice?
    private static let environmentChanged = "环境状态已变化，请重试"
    private unowned let model: AppModel
    private var loadTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var selection: DesktopArtifactStore.Selection?
    private var download: UUID?
    private var reloadAfterDownload = false
    private var keepLoadingVisible = false
    private var subscriptions: Set<AnyCancellable> = []
    private var observedDiskIDs: Set<String> = []
    private var observedSelectableDiskIDs: Set<String> = []
    private var observedBaseDiskID: String?
    private var catalog: DesktopAppCatalog { model.store.desktopCatalog }

    /// Real accounts' desktop disk IDs (selected account first). Never includes an unused `baseInfo.diskID`.
    var accountDiskIDs: [String] {
        Self.accountDiskIDs(selected: model.selected, runtimes: model.runtimes)
    }

    /// Candidate disk IDs for catalog selection and background refresh: real accounts' current disk IDs
    /// first, followed by upgrade target disk IDs (`systemUpgradeTarget` and `baseInfo?.diskID`)
    /// when at least one account can auto-upgrade.
    var selectableDiskIDs: [String] {
        Self.selectableDiskIDs(selected: model.selected, runtimes: model.runtimes, baseDiskID: model.baseInfo?.diskID)
    }

    private static func accountDiskIDs(selected: AccountRuntime?, runtimes: [AccountRuntime]) -> [String] {
        let selectedInRuntimes = selected.flatMap { candidate in
            runtimes.contains(where: { $0 === candidate }) ? candidate : nil
        }
        let diskIDs = [selectedInRuntimes?.config.desktopDiskID]
            + runtimes.map(\.config.desktopDiskID)
        var seen = Set<String>()
        return diskIDs.compactMap { $0 }.filter { seen.insert($0).inserted }
    }

    private static func selectableDiskIDs(selected: AccountRuntime?, runtimes: [AccountRuntime],
                                          baseDiskID: String?) -> [String] {
        var ids = accountDiskIDs(selected: selected, runtimes: runtimes)
        var seen = Set(ids)
        let upgradeable = runtimes.filter(\.canAutoUpgradeSystem)
        if !upgradeable.isEmpty {
            let selectedUpgradeable = selected.flatMap { candidate in
                upgradeable.contains(where: { $0 === candidate }) ? candidate : nil
            }
            for rt in ([selectedUpgradeable].compactMap { $0 } + upgradeable) {
                if let target = rt.systemUpgradeTarget, seen.insert(target).inserted {
                    ids.append(target)
                }
            }
            if let baseDiskID, seen.insert(baseDiskID).inserted {
                ids.append(baseDiskID)
            }
        }
        return ids
    }

    init(model: AppModel) {
        self.model = model
        observedDiskIDs = Set(accountDiskIDs)
        observedSelectableDiskIDs = Set(selectableDiskIDs)
        observedBaseDiskID = model.baseInfo?.diskID
        observeModelChanges()
        if catalog.allowsBackgroundAutoRefresh {
            _ = scheduleBackgroundRefresh()
        }
    }

    private func observeModelChanges() {
        model.$runtimes
            .dropFirst()
            .sink { [weak self] runtimes in
                self?.syncObservedDiskIDs(runtimes: runtimes)
            }
            .store(in: &subscriptions)

        model.anyChange
            .sink { [weak self] in
                self?.syncObservedDiskIDs()
            }
            .store(in: &subscriptions)

        model.$baseInfo
            .map { $0?.diskID }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] nextBaseDiskID in
                guard let self, nextBaseDiskID != self.observedBaseDiskID else { return }
                self.observedBaseDiskID = nextBaseDiskID
                self.observedSelectableDiskIDs = Set(self.selectableDiskIDs)
                if case .extensions? = self.model.sheet,
                   self.loadTask == nil, self.download == nil,
                   let index = self.catalog.index {
                    self.apply(index: index, hostVersion: self.model.desktopHostVersion())
                }
                guard self.catalog.allowsBackgroundAutoRefresh else { return }
                var requested = Set(self.selectableDiskIDs)
                if let nextBaseDiskID { requested.insert(nextBaseDiskID) }
                _ = self.scheduleBackgroundRefresh(forDiskIDs: requested)
            }
            .store(in: &subscriptions)

        catalog.$index
            .dropFirst()
            .sink { [weak self] index in
                guard let self, let index,
                      case .extensions? = self.model.sheet,
                      self.loadTask == nil, self.download == nil else { return }
                self.apply(index: index, hostVersion: self.model.desktopHostVersion())
            }
            .store(in: &subscriptions)
    }

    @discardableResult
    func scheduleBackgroundRefresh(forDiskIDs diskIDs: Set<String>? = nil,
                                   force: Bool = false) -> Task<Void, Never>? {
        let targets = diskIDs ?? Set(selectableDiskIDs)
        return catalog.refreshInBackgroundIfNeeded(forDiskIDs: targets, force: force)
    }

    func syncObservedDiskIDs(runtimes: [AccountRuntime]? = nil) {
        let resolvedRuntimes = runtimes ?? model.runtimes
        let current = Set(Self.accountDiskIDs(selected: model.selected, runtimes: resolvedRuntimes))
        let currentSelectable = Set(Self.selectableDiskIDs(selected: model.selected,
                                                           runtimes: resolvedRuntimes,
                                                           baseDiskID: model.baseInfo?.diskID))
        let accountsChanged = current != observedDiskIDs
        let selectableChanged = currentSelectable != observedSelectableDiskIDs
        guard accountsChanged || selectableChanged else { return }
        let removed = observedDiskIDs.subtracting(current)
        observedDiskIDs = current
        observedSelectableDiskIDs = currentSelectable
        if catalog.allowsBackgroundAutoRefresh {
            _ = catalog.refreshInBackgroundIfNeeded(forDiskIDs: currentSelectable)
        }
        if selectableChanged, case .extensions? = model.sheet,
           loadTask == nil, download == nil, let index = catalog.index {
            apply(index: index, hostVersion: model.desktopHostVersion())
        }
        if !removed.isEmpty {
            _ = reclaimOrphanBundles(retainingDiskIDs: currentSelectable)
        }
    }

    @discardableResult
    func reclaimOrphanBundles(retainingDiskIDs: Set<String>? = nil) -> Task<Set<String>, Never>? {
        guard download == nil, !removing else { return nil }
        return catalog.scheduleOrphanReclamation(retainingDiskIDs: retainingDiskIDs ?? Set(selectableDiskIDs))
    }

    func load(refresh: (() async throws -> DesktopAppIndex)? = nil) {
        guard case .extensions? = model.sheet, loadTask == nil else { return }
        guard download == nil else { reloadAfterDownload = true; return }
        selection = nil
        catalog.reload()
        listing = .loading
        guard catalog.library != nil else { return }
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let index = try await (refresh ?? { try await self.catalog.refresh() })()
                guard !Task.isCancelled else { return }
                apply(index: index, hostVersion: model.desktopHostVersion())
            } catch {
                guard !Task.isCancelled else { return }
                listing = .failed(DesktopAppUX.listingError(error))
            }
            keepLoadingVisible = false
            loadTask = nil
        }
    }

    func apply(index: DesktopAppIndex, hostVersion: String) {
        let candidateDiskIDs = selectableDiskIDs
        selection = candidateDiskIDs.lazy.compactMap { id in
            try? self.catalog.artifacts.selection(index: index, baseDiskID: id, hostVersion: hostVersion)
        }.first
        listing = .loaded(index.apps.map { app in
            let block: ExtensionsSheetSpec.IndexItem.Block?
            if !app.supports(hostVersion: hostVersion) {
                block = .unsupported(ExtensionsSheetSpec.updateRequired)
            } else if selection != nil {
                block = nil
            } else if model.runtimes.isEmpty {
                let baseSupported = model.baseInfo.flatMap { info in
                    try? self.catalog.artifacts.selection(index: index, baseDiskID: info.diskID, hostVersion: hostVersion)
                } != nil
                block = .unsupported(baseSupported || model.baseInfo == nil
                                     ? DesktopAppUX.createAccountFirst
                                     : DesktopAppUX.unsupported)
            } else if candidateDiskIDs.isEmpty {
                block = .unsupported(DesktopAppUX.legacyAccountsOnly)
            } else {
                block = .unsupported(DesktopAppUX.unsupported)
            }
            return .init(id: app.id, name: app.name, version: app.version, description: app.description, block: block)
        })
        if selection == nil, !candidateDiskIDs.isEmpty, catalog.allowsBackgroundAutoRefresh {
            _ = catalog.refreshInBackgroundIfNeeded(forDiskIDs: Set(candidateDiskIDs))
        }
    }

    func cancelLoad() {
        if notice?.text == Self.environmentChanged { notice = nil }
        loadTask?.cancel()
        loadTask = nil
        reloadAfterDownload = false
        keepLoadingVisible = false
    }

    func retry() {
        notice = nil
        load()
    }

    struct AccountContext: Equatable {
        enum State: Equatable {
            case update(current: String, target: String, timing: DesktopAppRowSpec.UpdateTiming)
            case hasRecord(detail: String, isError: Bool)
            case readyToInstall
            case blocked(reason: String, help: String, isError: Bool)
            case notCached
        }

        let state: State
    }

    var hasCachedBundle: Bool {
        catalog.library?.entries.contains(where: { !$0.bundles.isEmpty }) == true
    }

    @discardableResult
    func handoffFirstInstall(for rt: AccountRuntime) -> Bool {
        guard case .extensions? = model.sheet,
              model.desktopFirstInstallTarget(for: rt) != nil else { return false }
        model.scheduleAfterSheetDismiss { [weak model, weak rt] in
            guard let model, let rt,
                  model.sheet == nil,
                  model.desktopFirstInstallTarget(for: rt) != nil else { return }
            model.setTab(.overview, byUser: false)
            model.requestDesktopOpen(rt)
        }
        model.sheet = nil
        return true
    }

    @discardableResult
    func handoffUpdate(for rt: AccountRuntime?) -> Bool {
        guard case .extensions? = model.sheet, let rt, model.extensionsCatalog.targetAccount === rt,
              let prompt = model.desktopCoordinator.availableUpdate(for: rt) else {
            notice = .advisory(Self.environmentChanged)
            return false
        }
        notice = nil
        let state = rt.vmState
        model.scheduleAfterSheetDismiss { [weak model, weak rt] in
            guard let model, !model.isQuitting else { return }
            guard let rt, model.sheet == nil, model.dialog == nil, model.selected === rt,
                  model.runtime(rt.id) === rt, rt.vmState == state,
                  state != .running || rt.readyVM == prompt.sourceVM else {
                model.showToast(Self.environmentChanged)
                return
            }
            guard let current = model.desktopCoordinator.availableUpdate(for: rt),
                  current.currentVersion == prompt.currentVersion, current.selection == prompt.selection else {
                model.showToast("应用列表已更新")
                return
            }
            model.setTab(.overview, byUser: false)
            model.dialog = .desktopOpen(current)
        }
        model.sheet = nil
        return true
    }

    private static func needsNetwork(_ rt: AccountRuntime) -> Bool {
        NodeWizard.needsBinding(rt) || rt.mode == .offline
    }

    func install(forDiskID targetDiskID: String? = nil, hostVersion: String? = nil,
                 target: AccountRuntime? = nil, sessionID: UUID? = nil) {
        if let target, Self.needsNetwork(target) { return }
        let targetSelection: DesktopArtifactStore.Selection?
        if let targetDiskID {
            guard let index = catalog.index else { return }
            targetSelection = try? catalog.artifacts.selection(
                index: index,
                baseDiskID: targetDiskID,
                hostVersion: hostVersion ?? model.desktopHostVersion()
            )
        } else if let target, let index = catalog.index {
            let resolvedVersion = hostVersion ?? model.desktopHostVersion()
            let candidates = [target.config.desktopDiskID,
                              target.canAutoUpgradeSystem ? target.systemUpgradeTarget : nil].compactMap { $0 }
            targetSelection = candidates.lazy.compactMap { diskID in
                try? self.catalog.artifacts.selection(index: index, baseDiskID: diskID, hostVersion: resolvedVersion)
            }.first ?? selection
        } else {
            targetSelection = selection
        }
        guard let targetSelection, download == nil, !removing else { return }
        let token = UUID()
        download = token
        notice = nil
        progress = .init(receivedBytes: 0, totalBytes: targetSelection.downloadBytes)
        downloadTask = Task { [weak self] in
            guard let self else { return }
            var cached = false
            defer {
                if self.download == token {
                    self.download = nil
                    self.downloadTask = nil
                    self.progress = nil
                }
                if !cached, reloadAfterDownload {
                    reloadAfterDownload = false
                    load()
                }
            }
            do {
                if let target, Self.needsNetwork(target) { return }
                try await catalog.cache(targetSelection) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.download == token else { return }
                        self.progress = progress
                    }
                }
                guard self.download == token else { return }
                cached = true
                self.download = nil
                self.downloadTask = nil
                self.progress = nil
                if let target, let sessionID,
                   self.model.extensionsCatalog.isActiveSession(sessionID, target: target),
                   self.handoffFirstInstall(for: target) {
                    reloadAfterDownload = false
                    return
                }
                if reloadAfterDownload {
                    reloadAfterDownload = false
                    load()
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.download == token else { return }
                switch error as? DesktopAppError {
                case .authorizationChanged:
                    load()
                    notice = .advisory("应用列表已更新")
                case .expired:
                    load()
                    notice = .advisory("应用列表已过期")
                default:
                    notice = .failure("安装失败：\(DesktopAppUX.actionError(error))")
                }
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        download = nil
        progress = nil
        if reloadAfterDownload {
            reloadAfterDownload = false
            load()
        }
    }

    func remove() {
        guard !removing, download == nil else { return }
        removing = true
        notice = nil
        Task { [weak self] in
            guard let self else { return }
            defer { removing = false }
            do {
                try await catalog.remove(using: model.runtimes)
                for rt in model.runtimes {
                    model.setSidebarVisibility(true, for: .tab(.application), in: rt)
                }
                if case .extensions? = model.sheet, listing == .loading {
                    keepLoadingVisible = true
                    load() // Joins an in-flight listing, or starts one if none is left.
                }
            } catch { notice = .failure("移除失败：\(DesktopAppUX.actionError(error))") }
        }
    }

    var visibleSpec: ExtensionsSheetSpec? {
        visibleSpec(for: model.extensionsCatalog.targetAccount)
    }

    func visibleSpec(for target: AccountRuntime?) -> ExtensionsSheetSpec? {
        let library = catalog.library.map { library in
            library.entries.compactMap { entry -> ExtensionsSheetSpec.InstalledItem? in
                guard let bundle = entry.bundles.max(by: {
                    guard let left = DebianVersion($0.version), let right = DebianVersion($1.version) else { return false }
                    return left < right
                }) else { return nil }
                var item = ExtensionsSheetSpec.InstalledItem(id: entry.id, name: entry.name, version: bundle.version,
                                                             description: entry.description, local: false)
                if removing {
                    item.removal = .active
                } else if entry.state == .removing {
                    let active = model.runtimes.filter { runtime in
                        entry.pendingAccounts?.contains(runtime.id) != false && runtime.desktopApps.exitTarget != nil
                    }.map(\.config.displayName)
                    item.removal = entry.pendingAccounts == [] ? .pendingCleanup :
                        (active.isEmpty ? .pendingUninstall : .pendingAccounts(active))
                }
                return item
            }
        }
        let account = target.map(accountContext(for:))
        let spec = Self.spec(listing: listing, library: library, progress: progress, account: account)
        return spec.showsApplications(installing: progress != nil, notice: notice?.text,
                                      afterRemoval: keepLoadingVisible) ? spec : nil
    }

    func accountContext(for rt: AccountRuntime) -> AccountContext {
        let presentation = model.desktopPresentation(for: rt)
        let row = model.desktopRow(for: rt)
        if model.desktopRowVisible(for: rt) {
            let normalInstalled = presentation.installed != nil
                && !presentation.diskMismatch
                && !presentation.recordUnreadable
                && presentation.pending == nil
                && model.desktopActions[ObjectIdentifier(rt)] == nil
                && model.capacityWarning(for: rt) == nil
                && row?.spec.red != true
            if normalInstalled, let version = presentation.installed?.version {
                if let timing = row?.spec.updateTiming, let target = catalog.index?.apps.first?.version {
                    return .init(state: .update(current: version, target: target, timing: timing))
                }
                return .init(state: .hasRecord(detail: ExtensionsSheetSpec.detail(version, ExtensionsSheetSpec.installedInAccount), isError: false))
            }
            return .init(state: .hasRecord(detail: row?.spec.text ?? ExtensionsSheetSpec.installedInAccount, isError: row?.spec.red ?? false))
        }
        if Self.needsNetwork(rt) {
            return .init(state: .blocked(reason: DesktopAppUX.binding, help: DesktopAppUX.binding, isError: false))
        }
        guard hasCachedBundle else {
            return .init(state: .notCached)
        }
        if row?.spec.open == .firstInstall {
            return .init(state: .readyToInstall)
        }
        let reason = row?.spec.text ?? DesktopAppUX.unsupported
        let help = row?.spec.help ?? reason
        return .init(state: .blocked(reason: reason, help: help, isError: row?.spec.red ?? false))
    }

    static func spec(listing: ExtensionsSheetSpec.Listing, library: [ExtensionsSheetSpec.InstalledItem]?,
                     progress: DesktopArtifactStore.DownloadProgress? = nil,
                     account: AccountContext? = nil) -> ExtensionsSheetSpec {
        guard let library else {
            return .init(status: DesktopAppUX.libraryUnreadable, statusIsError: true, retry: true, libraryUnreadable: true, rows: [])
        }
        let installing = progress.map {
            [DesktopGuest.appID: ExtensionsSheetSpec.progress(received: Int64($0.receivedBytes), total: Int64($0.totalBytes))]
        } ?? [:]
        let base = ExtensionsSheetSpec.derive(listing: listing, library: library, installing: installing)
        guard let account else { return base }
        let cachedIDs = Set(library.map(\.id))
        let rows = base.rows.map { row -> ExtensionsSheetSpec.Row in
            switch row.action {
            case .removing, .resumeRemoval, .installing:
                return row
            default:
                break
            }
            switch account.state {
            case .update(let current, let target, let timing):
                let detail = ExtensionsSheetSpec.detail("\(current) → \(target)", timing == .afterExit ? timing.rawValue : nil)
                let cached = cachedIDs.contains(row.id)
                let action: ExtensionsSheetSpec.Action = timing == .now
                    ? .updateApplication(cached: cached)
                    : (cached ? .remove : row.action)
                return .init(id: row.id, name: row.name, detail: detail, badge: row.badge, action: action)
            case .hasRecord(let detail, let isError):
                let action: ExtensionsSheetSpec.Action = (cachedIDs.contains(row.id) || row.action == .remove)
                    ? .remove
                    : row.action
                return .init(id: row.id, name: row.name, detail: detail, detailIsError: isError,
                             badge: row.badge, action: action)
            case .readyToInstall:
                guard cachedIDs.contains(row.id) else { return row }
                return .init(id: row.id, name: row.name, detail: row.detail, badge: row.badge, action: .install)
            case .blocked(let reason, let help, let isError):
                guard cachedIDs.contains(row.id) || row.action == .install else { return row }
                return .init(id: row.id, name: row.name, detail: reason, detailIsError: isError,
                             badge: row.badge, action: .installDisabled(help))
            case .notCached:
                return row
            }
        }
        return .init(status: base.status, statusIsError: base.statusIsError, retry: base.retry,
                     libraryUnreadable: base.libraryUnreadable, rows: rows)
    }
}

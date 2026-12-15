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
    /// first, followed by upgrade target disk IDs (`upgradeManifest()?.diskID` and `baseInfo?.diskID`)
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
                if let target = rt.upgradeManifest()?.diskID, seen.insert(target).inserted {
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
                    self.apply(index: index, hostVersion: ExtensionsCatalog.appVersion)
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
                self.apply(index: index, hostVersion: ExtensionsCatalog.appVersion)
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
            apply(index: index, hostVersion: ExtensionsCatalog.appVersion)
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
                apply(index: index, hostVersion: ExtensionsCatalog.appVersion)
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
        loadTask?.cancel()
        loadTask = nil
        reloadAfterDownload = false
        keepLoadingVisible = false
    }

    func retry() {
        notice = nil
        load()
    }

    func install(forDiskID targetDiskID: String? = nil, hostVersion: String? = nil) {
        let targetSelection: DesktopArtifactStore.Selection?
        if let targetDiskID {
            guard let index = catalog.index else { return }
            targetSelection = try? catalog.artifacts.selection(
                index: index,
                baseDiskID: targetDiskID,
                hostVersion: hostVersion ?? ExtensionsCatalog.appVersion
            )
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
            defer {
                if self.download == token {
                    self.download = nil
                    self.downloadTask = nil
                    self.progress = nil
                }
                if reloadAfterDownload {
                    reloadAfterDownload = false
                    load()
                }
            }
            do {
                try await catalog.cache(targetSelection) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.download == token else { return }
                        self.progress = progress
                    }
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
                if case .extensions? = model.sheet, listing == .loading {
                    keepLoadingVisible = true
                    load() // Joins an in-flight listing, or starts one if none is left.
                }
            } catch { notice = .failure("移除失败：\(DesktopAppUX.actionError(error))") }
        }
    }

    var visibleSpec: ExtensionsSheetSpec? {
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
        let spec = Self.spec(listing: listing, library: library, progress: progress)
        return spec.showsApplications(installing: progress != nil, notice: notice?.text,
                                      afterRemoval: keepLoadingVisible) ? spec : nil
    }

    static func spec(listing: ExtensionsSheetSpec.Listing, library: [ExtensionsSheetSpec.InstalledItem]?,
                     progress: DesktopArtifactStore.DownloadProgress? = nil) -> ExtensionsSheetSpec {
        guard let library else {
            return .init(status: "无法读取已安装的应用", statusIsError: true, retry: true, libraryUnreadable: true, rows: [])
        }
        let installing = progress.map {
            [DesktopGuest.appID: ExtensionsSheetSpec.progress(received: Int64($0.receivedBytes), total: Int64($0.totalBytes))]
        } ?? [:]
        return .derive(listing: listing, library: library, installing: installing)
    }
}

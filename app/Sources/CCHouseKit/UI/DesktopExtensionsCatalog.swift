import CCHCore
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
    private var selection: DesktopArtifactStore.Selection?
    private var download: UUID?
    private var reloadAfterDownload = false
    private var keepLoadingVisible = false
    private var catalog: DesktopAppCatalog { model.store.desktopCatalog }

    init(model: AppModel) { self.model = model }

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
                let index = try await (refresh ?? catalog.refresh)()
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
        let diskIDs = [model.baseInfo?.diskID, model.selected?.config.baseDiskID]
            + model.runtimes.map(\.config.baseDiskID)
        var seen = Set<String>()
        let localDiskIDs = diskIDs.compactMap { $0 }.filter { seen.insert($0).inserted }
        selection = localDiskIDs.lazy.compactMap { id in
            try? self.catalog.artifacts.selection(index: index, baseDiskID: id, hostVersion: hostVersion)
        }.first
        listing = .loaded(index.apps.map { app in
            let block: ExtensionsSheetSpec.IndexItem.Block?
            if !app.supports(hostVersion: hostVersion) { block = .updateRequired }
            else {
                block = Self.runtimeBlock(matchesLocalDisk: selection != nil,
                                          updateDisk: model.baseUpdateAvailable ? model.baseSetup.manifest?.diskID : nil,
                                          supportedDisks: app.variants.map(\.baseDiskID))
            }
            return .init(id: app.id, name: app.name, version: app.version, description: app.description, block: block)
        })
    }

    static func runtimeBlock(matchesLocalDisk: Bool, updateDisk: String?,
                             supportedDisks: [String]) -> ExtensionsSheetSpec.IndexItem.Block? {
        if matchesLocalDisk { return nil }
        if let updateDisk, supportedDisks.contains(updateDisk) { return .updateBase }
        return .unsupported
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

    func install() {
        guard let selection, download == nil, !removing else { return }
        let token = UUID()
        download = token
        notice = nil
        progress = .init(receivedBytes: 0, totalBytes: selection.downloadBytes)
        Task { [weak self] in
            guard let self else { return }
            defer {
                download = nil
                progress = nil
                if reloadAfterDownload {
                    reloadAfterDownload = false
                    load()
                }
            }
            do {
                try await catalog.cache(selection) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.download == token else { return }
                        self.progress = progress
                    }
                }
            } catch {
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

import AppKit
import CCHCore
import SwiftUI

/// The official index, installs and removals behind the 「扩展」 sheet. Owned by the model so an install
/// or removal keeps going after the sheet closes; the 概览 card follows the published library.
@MainActor
final class ExtensionsCatalog: ObservableObject {
    @Published private(set) var listing: ExtensionsSheetSpec.Listing = .loading
    /// Extension id → 已下载 / 总量 MB.
    @Published private(set) var installing: [String: String] = [:]
    @Published private(set) var removing: Set<String> = []
    /// 扩展列表已更新 / 已过期 or an install / removal failure, until the next action.
    @Published private(set) var notice: String?

    private unowned let model: AppModel
    private var index: PluginIndex?
    private var loadTask: Task<Void, Never>?
    /// A list read waits for running installs: both need the library lock.
    private var reloadAfterInstall = false

    init(model: AppModel) { self.model = model }

    private var artifacts: PluginArtifactStore { PluginArtifactStore(paths: model.store.paths) }

    private static var appVersion: String {
        let version = MaintenanceCenter.appVersion
        guard AppDelegate.isDevBuild(), version.hasSuffix("-dev") else { return version }
        return String(version.dropLast("-dev".count))
    }

    /// Read the signed index; only while the sheet is open.
    func load() {
        guard case .extensions? = model.sheet, loadTask == nil else { return }
        guard installing.isEmpty else { reloadAfterInstall = true; return }
        index = nil
        listing = .loading
        refreshLibrary()
        guard model.store.pluginLibrary != nil else { return }
        let artifacts = self.artifacts
        loadTask = Task { [weak self] in
            let result: Result<PluginIndex, Error>
            do { result = .success(try await artifacts.fetchOfficialIndex()) } catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            self.loadTask = nil
            switch result {
            case .success(let index):
                self.index = index
                let appVersion = Self.appVersion
                self.listing = .loaded(index.plugins.map {
                    .init(id: $0.id, name: $0.name, version: $0.version, description: $0.description,
                          installable: $0.isInstallable(appVersion: appVersion))
                })
            case .failure(let error):
                let reason = ExtensionsSheetSpec.failureReason(error)
                self.listing = .failed(reason)
                if reason == ExtensionsSheetSpec.libraryUnreadable { self.refreshLibrary() }
            }
        }
    }

    func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
        reloadAfterInstall = false
    }

    func retry() {
        notice = nil
        load()
    }

    func install(_ id: String) {
        guard case .extensions? = model.sheet, let index, installing[id] == nil,
              let entry = index.plugins.first(where: { $0.id == id }) else { return }
        notice = nil
        installing[id] = ExtensionsSheetSpec.progress(received: 0, total: Int64(entry.size))
        let artifacts = self.artifacts
        let part = model.store.paths.pluginPartDir.appendingPathComponent("\(entry.sha256).part")
        let appVersion = Self.appVersion
        // The download writes a resumable `.part` file; its size is the progress.
        let meter = Task { [weak self] in
            while !Task.isCancelled {
                let size = (try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? NSNumber)?.int64Value
                if let size, let self, self.installing[id] != nil {
                    let progress = ExtensionsSheetSpec.progress(received: size, total: Int64(entry.size))
                    if self.installing[id] != progress { self.installing[id] = progress }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        Task { [weak self] in
            var failure: Error?
            do { _ = try await artifacts.installOfficial(id: id, from: index, appVersion: appVersion) } catch { failure = error }
            meter.cancel()
            guard let self else { return }
            self.installing[id] = nil
            if let failure {
                switch failure as? PluginStoreError {
                case .indexUpdated?:
                    self.notice = ExtensionsSheetSpec.indexUpdated
                    self.reloadAfterInstall = true
                case .indexExpired?:
                    self.notice = ExtensionsSheetSpec.indexExpired
                    self.reloadAfterInstall = true
                case .alreadyInstalled?:
                    break
                default:
                    self.notice = "安装失败：\(Self.installFailure(failure))"
                }
            }
            self.refreshLibrary()
            if self.installing.isEmpty, self.reloadAfterInstall {
                self.reloadAfterInstall = false
                self.load()
            }
        }
    }

    func remove(_ id: String) {
        guard !removing.contains(id) else { return }
        notice = nil
        removing.insert(id)
        Task { [weak self] in
            guard let self else { return }
            do { try await self.model.plugins.remove(id) } catch {
                self.notice = "移除失败：\(PluginManager.errorMessage(error))"
            }
            self.removing.remove(id)
            self.refreshLibrary()
        }
    }

    /// Publishes the library (or its unreadable state) to the 概览 card and this sheet.
    private func refreshLibrary() {
        _ = try? model.plugins.list()
    }

    static func installFailure(_ error: Error) -> String {
        if error is URLError || (error as? PluginStoreError) == .invalidDownload { return "无法下载，请稍后重试" }
        if (error as? PluginStoreError) == .appUpdateRequired { return ExtensionsSheetSpec.updateRequired }
        return PluginManager.errorMessage(error)
    }

    static func installedItems(_ library: PluginLibrary?) -> [ExtensionsSheetSpec.InstalledItem]? {
        library.map { library in
            library.plugins.map {
                .init(id: $0.id, name: $0.name, version: $0.version, description: $0.description,
                      local: $0.source == .local, removing: $0.state == .removing)
            }
        }
    }
}

/// 「扩展」 (docs/ux/README.md §11.2): one grouped list, 安装 / 移除 per row, 完成 as the only primary.
struct ExtensionsSheet: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var catalog: ExtensionsCatalog
    /// Offscreen snapshots pin the list instead of reading the index.
    var preview: ExtensionsSheetSpec?
    @State private var confirmRemoval: ExtensionsSheetSpec.Row?

    private var spec: ExtensionsSheetSpec {
        preview ?? .derive(listing: catalog.listing,
                           library: ExtensionsCatalog.installedItems(model.store.pluginLibrary),
                           installing: catalog.installing, removing: catalog.removing)
    }

    var body: some View {
        let spec = spec
        CCSheet(ExtensionsSheetSpec.title, bodySpacing: 12, onClose: { model.sheet = nil }) {
            Text(ExtensionsSheetSpec.note)
                .font(.system(size: 12)).foregroundStyle(Palette.ink2)
                .fixedSize(horizontal: false, vertical: true)
            if let status = spec.status {
                HStack(spacing: 8) {
                    if !spec.statusIsError { ProgressView().controlSize(.small) }
                    Text(status)
                        .font(.system(size: 12))
                        .foregroundStyle(spec.statusIsError ? Palette.red : Palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if spec.retry {
                        Button(ExtensionsSheetSpec.retry) { catalog.retry() }.buttonStyle(.ccLink)
                    }
                }
            }
            if !spec.libraryUnreadable, preview == nil, let notice = catalog.notice {
                Text(notice).font(.system(size: 12)).foregroundStyle(Palette.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !spec.rows.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(spec.rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Rectangle().fill(Palette.hairline).frame(height: 0.5).padding(.leading, 12)
                        }
                        ExtensionsSheetRow(row: row, install: { catalog.install(row.id) },
                                           remove: { confirmRemoval = row })
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.controlSurface))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.5))
            }
        } footer: {
            Spacer()
            Button("完成") { model.sheet = nil }.buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)
        }
        .onAppear { if preview == nil { catalog.load() } }
        .alert(confirmRemoval.map { ExtensionsSheetSpec.removeTitle($0.name) } ?? "",
               isPresented: Binding(get: { confirmRemoval != nil }, set: { if !$0 { confirmRemoval = nil } }),
               presenting: confirmRemoval) { row in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { catalog.remove(row.id) }
        } message: { _ in
            Text(ExtensionsSheetSpec.removeMessage)
        }
    }
}

private struct ExtensionsSheetRow: View {
    var row: ExtensionsSheetSpec.Row
    var install: () -> Void
    var remove: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(row.name)
                        .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Palette.ink)
                        .lineLimit(1).truncationMode(.tail)
                    if let badge = row.badge {
                        Text(badge).font(.system(size: 11)).foregroundStyle(Palette.ink3).fixedSize()
                    }
                }
                Text(row.detail)
                    .font(.system(size: 12)).foregroundStyle(Palette.ink2)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            action
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    @ViewBuilder private var action: some View {
        switch row.action {
        case .install:
            Button("安装", action: install).buttonStyle(.cc)
        case .remove:
            Button("移除", action: remove).buttonStyle(.cc)
        case .updateRequired:
            HStack(spacing: 8) {
                Text(ExtensionsSheetSpec.updateRequired).font(.system(size: 11)).foregroundStyle(Palette.ink3).fixedSize()
                Button("安装", action: install).buttonStyle(.cc).disabled(true)
            }
            .help(ExtensionsSheetSpec.updateRequired)
        case .installing, .removing:
            Text(row.actionTitle)
                .font(.system(size: 12)).monospacedDigit().foregroundStyle(Palette.ink2)
                .fixedSize()
        }
    }
}

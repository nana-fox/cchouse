import AppKit
import CCHCore
import Combine
import SwiftUI

enum ExtensionsSheetNotice {
    case advisory(String)
    case failure(String)

    var text: String {
        switch self { case .advisory(let text), .failure(let text): text }
    }

    var color: Color {
        switch self { case .advisory: Palette.amber; case .failure: Palette.red }
    }
}

/// The model owns store operations so they continue after the 「扩展」 sheet closes.
@MainActor
final class ExtensionsCatalog: ObservableObject {
    @Published private(set) var listing: ExtensionsSheetSpec.Listing = .loading
    /// Extension id → 已下载 / 总量 MB.
    @Published private(set) var installing: [String: String] = [:]
    @Published private(set) var updating: [String: ExtensionsSheetSpec.Update] = [:]
    @Published private(set) var removing: Set<String> = []
    @Published private(set) var enabling: Set<String> = []
    /// An index notice or store operation failure, until the next action.
    @Published private(set) var notice: ExtensionsSheetNotice?
    let applications: DesktopExtensionsCatalog
    var artifactsOverride: PluginArtifactStore?

    private unowned let model: AppModel
    private weak var targetRuntime: AccountRuntime?
    private var targetAccountID: AccountID?
    private(set) var sheetSessionID: UUID?
    private var targetSink: AnyCancellable?
    private var index: PluginIndex?
    private var loadTask: Task<Void, Never>?
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    private var downloadTokens: [String: UUID] = [:]
    /// A list read waits for active downloads: they share the library lock.
    private var reloadAfterDownload = false
    private var downloading: Bool { !installing.isEmpty || !updating.isEmpty }

    init(model: AppModel) {
        self.model = model
        applications = DesktopExtensionsCatalog(model: model)
        index = model.plugins.cachedIndex
    }

    func indexIcon(for id: String) -> IndexIconRef? {
        index?.plugins.first(where: { $0.id == id })?.icon ?? model.plugins.indexIcon(for: id)
    }

    private var artifacts: PluginArtifactStore { artifactsOverride ?? PluginArtifactStore(paths: model.store.paths) }

    /// The live target account captured when opening the「扩展」sheet; returns nil if deleted or rebuilt.
    var targetAccount: AccountRuntime? {
        guard let rt = targetRuntime, let id = targetAccountID, model.runtime(id) === rt else { return nil }
        return rt
    }

    func isActiveSession(_ sessionID: UUID, target: AccountRuntime) -> Bool {
        guard case .extensions? = model.sheet, sheetSessionID == sessionID, targetAccount === target else { return false }
        return true
    }

    func beginSheetSession(target: AccountRuntime?) {
        targetSink = nil
        targetRuntime = target
        targetAccountID = target?.id
        sheetSessionID = UUID()
        targetSink = target?.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        objectWillChange.send()
    }

    func endSheetSession() {
        targetSink = nil
        targetRuntime = nil
        targetAccountID = nil
        sheetSessionID = nil
        cancelLoad()
        objectWillChange.send()
    }

    static func serviceAccess(for rt: AccountRuntime) -> ExtensionsSheetSpec.AccountContext.Access {
        if rt.plugins.settings == .unreadable { return .unreadable }
        guard rt.mode == .fixedNode, rt.config.proxy?.isPendingBinding != true,
              rt.activeBootNetworkOverride == nil else {
            return .disallowed(ExtensionsSheetSpec.networkRequiredHelp)
        }
        return .allowed
    }

    var accountContext: ExtensionsSheetSpec.AccountContext? {
        guard let rt = targetAccount else { return nil }
        let installedIDs: Set<String>
        if case .available(let settings) = rt.plugins.settings {
            installedIDs = Set(settings.plugins.keys)
        } else {
            installedIDs = []
        }
        return .init(name: rt.config.displayName, access: Self.serviceAccess(for: rt), installedPluginIDs: installedIDs)
    }

    static var appVersion: String {
        let version = MaintenanceCenter.appVersion
        guard AppDelegate.isDevBuild(), version.hasSuffix("-dev") else { return version }
        return String(version.dropLast("-dev".count))
    }

    /// Read the signed index; only while the sheet is open.
    func load() {
        guard case .extensions? = model.sheet, loadTask == nil else { return }
        guard !downloading else { reloadAfterDownload = true; return }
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
                self.model.plugins.didAcceptIndex(index)
                let appVersion = Self.appVersion
                self.listing = .loaded(index.plugins.map {
                    .init(id: $0.id, name: $0.name, version: $0.version, description: $0.description,
                          block: $0.isInstallable(appVersion: appVersion) ? nil : .updateRequired)
                })
            case .failure(let error):
                let reason = ExtensionsSheetSpec.failureReason(error)
                self.listing = .failed(reason)
                if reason == ExtensionsSheetSpec.libraryUnreadable { self.refreshLibrary() }
            }
        }
    }

    func cancelLoad() {
        applications.cancelLoad()
        loadTask?.cancel()
        loadTask = nil
        reloadAfterDownload = false
    }

    func retry() {
        notice = nil
        load()
    }

    func install(_ id: String) {
        guard case .extensions? = model.sheet, installing[id] == nil, updating[id] == nil, !enabling.contains(id) else { return }
        let capturedTarget = targetAccount
        let capturedSession = sheetSessionID
        if let capturedTarget {
            guard Self.serviceAccess(for: capturedTarget) == .allowed else { return }
            if model.store.pluginLibrary?.plugins.contains(where: { $0.id == id && $0.state == .installed }) == true {
                notice = nil
                Task { [weak self] in
                    await self?.enableForTarget(id, target: capturedTarget)
                }
                return
            }
        }
        guard let index, let entry = index.plugins.first(where: { $0.id == id }) else { return }
        notice = nil
        let token = beginTrackedDownload(id: id, updating: false,
                                         initialProgress: ExtensionsSheetSpec.progress(received: 0, total: Int64(entry.size)))
        let artifacts = self.artifacts
        let appVersion = Self.appVersion
        let meter = meter(for: entry) { [weak self] in
            guard self?.downloadTokens[id] == token else { return }
            if self?.installing[id] != $0 { self?.installing[id] = $0 }
        }
        downloadTasks[id] = Task { [weak self] in
            var failure: Error?
            do { _ = try await artifacts.installOfficial(id: id, from: index, appVersion: appVersion) } catch { failure = error }
            meter.cancel()
            guard let self, self.finishTrackedDownload(id: id, token: token) else { return }
            var downloadedOK = false
            if let failure, !(failure is CancellationError) {
                switch failure as? PluginStoreError {
                case .indexUpdated?:
                    self.notice = .advisory(ExtensionsSheetSpec.indexUpdated)
                    self.reloadAfterDownload = true
                case .indexExpired?:
                    self.notice = .advisory(ExtensionsSheetSpec.indexExpired)
                    self.reloadAfterDownload = true
                case .alreadyInstalled?:
                    downloadedOK = true
                default:
                    self.notice = .failure("安装失败：\(Self.installFailure(failure))")
                }
            } else if failure == nil {
                downloadedOK = true
            }
            self.downloadFinished()
            if downloadedOK, let capturedTarget, let capturedSession,
               self.isActiveSession(capturedSession, target: capturedTarget) {
                await self.enableForTarget(id, target: capturedTarget)
            }
        }
    }

    private func enableForTarget(_ id: String, target: AccountRuntime) async {
        guard model.runtime(target.id) === target, !enabling.contains(id) else { return }
        enabling.insert(id)
        defer { enabling.remove(id) }
        do {
            _ = try await model.plugins.enable(id, selection: .init(accountFlag: target.id.rawValue))
        } catch PluginControlError.timeout {
            // Intent is already written and live status is shown on the overview card.
        } catch is CancellationError {
            return
        } catch {
            notice = .failure("安装失败：\(PluginManager.errorMessage(error))")
        }
        refreshLibrary()
    }

    func hasKnownUpdate(_ id: String) -> Bool {
        if case .failed = listing { return false }
        guard let index = model.plugins.cachedIndex, !artifacts.isExpired(index),
              let entry = index.plugins.first(where: { $0.id == id }),
              let item = model.store.pluginLibrary?.plugins.first(where: { $0.id == id }) else { return false }
        return entry.isNewerCompatibleVersion(of: item, appVersion: Self.appVersion)
    }

    var updateVersions: [String: String] {
        guard let index, !artifacts.isExpired(index), let library = model.store.pluginLibrary else { return [:] }
        let installed = Dictionary(uniqueKeysWithValues: library.plugins.map { ($0.id, $0) })
        let appVersion = Self.appVersion
        return Dictionary(uniqueKeysWithValues: index.plugins.compactMap { entry in
            guard let item = installed[entry.id], entry.isNewerCompatibleVersion(of: item, appVersion: appVersion) else { return nil }
            return (entry.id, entry.version)
        })
    }

    func isRunning(_ id: String) -> Bool { model.plugins.isRunning(id) }

    func replacement(for installed: PluginLibrary.Entry) -> LocalReplacement? {
        guard let entry = index?.plugins.first(where: { $0.id == installed.id }) else { return nil }
        return LocalReplacement(installed, entry, appVersion: Self.appVersion)
    }

    func update(_ id: String, confirmed: LocalReplacement? = nil) {
        guard case .extensions? = model.sheet, updating[id] == nil, installing[id] == nil,
              !enabling.contains(id), !removing.contains(id) else { return }
        guard let index, let entry = index.plugins.first(where: { $0.id == id }),
              let installed = model.store.pluginLibrary?.plugins.first(where: { $0.id == id }),
              confirmed.map({ replacement(for: installed) == $0 }) ?? entry.canUpdate(installed, appVersion: Self.appVersion)
        else {
            notice = .advisory(ExtensionsSheetSpec.indexUpdated)
            load()
            return
        }
        notice = nil
        let token = beginTrackedDownload(id: id, updating: true,
                                         initialProgress: ExtensionsSheetSpec.progress(received: 0, total: Int64(entry.size)))
        let meter = meter(for: entry) { [weak self] in
            self?.reportUpdateProgress($0, id: id, token: token)
        }
        downloadTasks[id] = Task { [weak self] in
            defer { meter.cancel() }
            guard let self else { return }
            var failure: Error?
            do {
                try await self.model.plugins.update(id, from: index, appVersion: Self.appVersion, confirmed: confirmed) {
                    meter.cancel()
                    let total = Int64(entry.size)
                    self.reportUpdateProgress(ExtensionsSheetSpec.progress(received: total, total: total), id: id, token: token)
                }
            } catch {
                failure = error
            }
            guard self.finishTrackedDownload(id: id, token: token) else { return }
            if let failure {
                switch failure {
                case is CancellationError:
                    break
                case PluginStoreError.indexUpdated:
                    self.notice = .advisory(ExtensionsSheetSpec.indexUpdated)
                    self.reloadAfterDownload = true
                case PluginStoreError.indexExpired:
                    self.notice = .advisory(ExtensionsSheetSpec.indexExpired)
                    self.reloadAfterDownload = true
                case PluginStoreError.settingsUnreadable where self.model.store.pluginLibrary == nil:
                    self.reloadAfterDownload = false
                    return
                case PluginManager.UpdateFailure.accountBusy:
                    self.notice = .failure("\(ExtensionsSheetSpec.updateFailed)。环境正在执行其他操作。")
                case PluginManager.UpdateFailure.trialNeedsEnvironment:
                    self.notice = .advisory("仍为旧版本。请先打开一个装有 Magpie 的独立网络环境，再更新。")
                case PluginManager.UpdateFailure.trialUnsupported(let name):
                    self.notice = .advisory("「\(name)」暂不支持启动检查。请重启该环境。若另有支持检查的环境已打开且装有 Magpie，也可先关闭「\(name)」再更新。")
                case PluginManager.UpdateFailure.trialUnconfirmed(let name):
                    self.notice = .advisory("尚未确认新版能否在「\(name)」启动，仍为旧版本。请等环境就绪后重试，若仍失败，请重启该环境。")
                case PluginManager.UpdateFailure.trialFailed(let name):
                    self.notice = .failure("「\(name)」的新版启动检查没通过，仍为旧版本。")
                case PluginManager.UpdateFailure.cancelledUnconfirmed:
                    self.notice = .advisory("更新已取消，尚未确认旧版恢复，请检查扩展状态。")
                case PluginManager.UpdateFailure.retainedOldVersion:
                    self.notice = .failure(ExtensionsSheetSpec.updateFailed)
                case PluginManager.UpdateFailure.activeHostInterfaceUnavailable:
                    self.notice = .failure("\(ExtensionsSheetSpec.updateFailed)。请先在概览中断开本机 Claude Code 接入。")
                default:
                    self.notice = .failure("更新失败：\(Self.installFailure(failure))")
                }
            }
            self.downloadFinished()
        }
    }

    @discardableResult
    func beginTrackedDownload(id: String, updating isUpdating: Bool, initialProgress: String) -> UUID {
        let token = UUID()
        downloadTokens[id] = token
        if isUpdating {
            updating[id] = .progress(initialProgress)
        } else {
            installing[id] = initialProgress
        }
        return token
    }

    /// Returns true only if `token` is still the active download for `id`; stale cancelled tasks must not
    /// clear a restarted download's task handle or progress state.
    func finishTrackedDownload(id: String, token: UUID) -> Bool {
        guard downloadTokens[id] == token else { return false }
        downloadTokens[id] = nil
        downloadTasks[id] = nil
        installing[id] = nil
        updating[id] = nil
        return true
    }

    private func reportUpdateProgress(_ progress: String, id: String, token: UUID) {
        guard downloadTokens[id] == token, case .progress(let current) = updating[id], current != progress else { return }
        updating[id] = .progress(progress)
    }

    func cancelDownload(_ id: String) {
        if case .cancelling = updating[id] { return }
        downloadTasks[id]?.cancel()
        // Keep the update busy until the guest and the library lease are done.
        if updating[id] != nil {
            updating[id] = .cancelling(waitingForTrial: model.plugins.activeTrialID == id)
            return
        }
        downloadTokens[id] = nil
        downloadTasks[id] = nil
        installing[id] = nil
        updating[id] = nil
        downloadFinished()
    }

    private func meter(for entry: PluginIndex.Entry, report: @escaping @MainActor (String) -> Void) -> Task<Void, Never> {
        // The download writes a resumable `.part` file; its size is the progress.
        let part = model.store.paths.pluginPartDir.appendingPathComponent("\(entry.sha256).part")
        return Task {
            while !Task.isCancelled {
                if let size = (try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? NSNumber)?.int64Value {
                    report(ExtensionsSheetSpec.progress(received: size, total: Int64(entry.size)))
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func downloadFinished() {
        refreshLibrary()
        if !downloading, reloadAfterDownload {
            reloadAfterDownload = false
            load()
        }
    }

    func remove(_ id: String, from target: AccountRuntime? = nil) {
        guard !removing.contains(id), updating[id] == nil else { return }
        notice = nil
        removing.insert(id)
        Task { [weak self] in
            guard let self else { return }
            do {
                if let target {
                    guard self.model.runtime(target.id) === target else {
                        self.removing.remove(id)
                        return
                    }
                    _ = try await self.model.plugins.remove(id, from: .init(accountFlag: target.id.rawValue))
                } else {
                    try await self.model.plugins.remove(id)
                }
            } catch {
                self.notice = .failure("移除失败：\(PluginManager.errorMessage(error))")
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
                      local: $0.source == .local, removal: $0.state == .removing ? .active : nil)
            }
        }
    }
}

/// 「扩展」 (docs/ux/README.md §11.2): one list with conditional groups and 完成 as the only primary.
struct ExtensionsSheet: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var catalog: ExtensionsCatalog
    @ObservedObject private var applications: DesktopExtensionsCatalog
    /// Offscreen snapshots pin the list instead of reading the index.
    var preview: ExtensionsSheetSpec?
    var applicationPreview: ExtensionsSheetSpec?
    @State private var confirmation: Confirmation?

    private enum Confirmation {
        static let magpieNotice = "Magpie 以环境用户身份运行，能读写这个环境里的 Claude 登录、设置和文件，不能直接访问 Mac 上的文件。"
        case installMagpie
        case remove(ExtensionsSheetSpec.Row, application: Bool, account: AccountRuntime?)
        case update(ExtensionsSheetSpec.Row, replacement: LocalReplacement?, running: Bool)

        @MainActor var title: String {
            switch self {
            case .installMagpie: "安装 Magpie？"
            case let .remove(row, false, account?):
                ExtensionsSheetSpec.accountRemoveTitle(account: account.config.displayName, name: row.name)
            case let .remove(row, _, _):
                ExtensionsSheetSpec.removeTitle(row.name)
            case let .update(row, _, _):
                ExtensionsSheetSpec.updateTitle(row.name)
            }
        }

        var message: String {
            switch self {
            case .installMagpie: Self.magpieNotice
            case .remove(_, true, _): DesktopAppUX.removeNote
            case let .remove(_, false, account) where account != nil: ExtensionsSheetSpec.accountRemoveMessage
            case .remove: ExtensionsSheetSpec.removeMessage
            case let .update(row, replacement, running):
                ExtensionsSheetSpec.updateMessage(versions: row.detail, running: running, replacingLocal: replacement != nil)
                    + (row.id == "magpie" ? "\n" + Self.magpieNotice : "")
            }
        }
    }

    init(catalog: ExtensionsCatalog, preview: ExtensionsSheetSpec? = nil, applicationPreview: ExtensionsSheetSpec? = nil) {
        self.catalog = catalog
        applications = catalog.applications
        self.preview = preview
        self.applicationPreview = applicationPreview
    }

    private var spec: ExtensionsSheetSpec {
        preview ?? .derive(listing: catalog.listing,
                           library: ExtensionsCatalog.installedItems(model.store.pluginLibrary),
                           installing: catalog.installing, removing: catalog.removing,
                           updateVersions: catalog.updateVersions, updating: catalog.updating,
                           account: catalog.accountContext)
    }

    private var applicationSpec: ExtensionsSheetSpec? {
        if let applicationPreview {
            return applicationPreview.showsApplications() ? applicationPreview : nil
        }
        return preview == nil ? applications.visibleSpec(for: catalog.targetAccount) : nil
    }

    var body: some View {
        let services = spec
        let applicationSpec = self.applicationSpec
        CCSheet(ExtensionsSheetSpec.title, subtitle: services.subtitle, bodySpacing: 12, onClose: { model.sheet = nil }) {
            CCGroupBox {
                let sharedFailure = applicationSpec?.status == "无法连接" && services.status == "无法连接"
                if sharedFailure {
                    HStack {
                        Text("无法加载扩展列表").font(.cc(.footnote)).foregroundStyle(Palette.red)
                        Spacer()
                        Button(ExtensionsSheetSpec.retry) {
                            applications.retry()
                            catalog.retry()
                        }.buttonStyle(.ccLink)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 10)
                }
                if let applicationSpec, !sharedFailure || !applicationSpec.rows.isEmpty || applications.notice != nil {
                    if sharedFailure { CCGroupDivider() }
                    group("应用", spec: applicationSpec, hideStatus: sharedFailure,
                          notice: applicationPreview == nil ? applications.notice : nil, application: true)
                }
                if !sharedFailure || !services.rows.isEmpty || catalog.notice != nil {
                    if applicationSpec != nil { CCGroupDivider() }
                    group(applicationSpec == nil ? nil : "服务", spec: services, hideStatus: sharedFailure,
                          notice: preview == nil ? catalog.notice : nil, application: false)
                }
            }
        } footer: {
            Spacer()
            Button("完成") { model.sheet = nil }.buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)
        }
        .onAppear {
            guard preview == nil else { return }
            catalog.load()
            if applicationPreview == nil { applications.load() }
        }
        .alert(confirmation?.title ?? "",
               isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { action in
            Button("取消", role: .cancel) {}
            switch action {
            case .installMagpie:
                Button("安装") { catalog.install("magpie") }
            case let .remove(row, application, account):
                Button("移除", role: .destructive) {
                    if application {
                        applications.remove()
                    } else if let account {
                        guard model.runtime(account.id) === account else { return }
                        catalog.remove(row.id, from: account)
                    } else {
                        catalog.remove(row.id, from: nil)
                    }
                }
            case let .update(row, replacement, _):
                Button("更新") { catalog.update(row.id, confirmed: replacement) }
            }
        } message: { action in
            Text(action.message)
        }
    }

    private func group(_ title: String?, spec: ExtensionsSheetSpec, hideStatus: Bool,
                       notice: ExtensionsSheetNotice?, application: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            let header = title != nil || (!hideStatus && spec.status != nil) || notice != nil
            if header {
                VStack(alignment: .leading, spacing: 5) {
                    if let title {
                        Text(title).font(.cc(.emphasis, weight: .semibold)).foregroundStyle(Palette.ink)
                            .accessibilityAddTraits(.isHeader)
                    }
                    if !hideStatus, let status = spec.status {
                        HStack(spacing: 8) {
                            if !spec.statusIsError { ProgressView().controlSize(.small) }
                            Text(status)
                                .font(.cc(.footnote))
                                .foregroundStyle(spec.statusIsError ? Palette.red : Palette.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            if spec.retry {
                                Button(ExtensionsSheetSpec.retry) {
                                    if application { applications.retry() } else { catalog.retry() }
                                }.buttonStyle(.ccLink)
                                .accessibilityLabel("重试读取\(title ?? ExtensionsSheetSpec.title)列表")
                            }
                        }
                    }
                    if !spec.libraryUnreadable, let notice {
                        Text(notice.text).font(.cc(.footnote)).foregroundStyle(notice.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
            }
            if spec.rows.isEmpty, spec.status == nil, notice == nil, !spec.libraryUnreadable {
                if header { CCGroupDivider() }
                Text("暂无可用扩展")
                    .font(.cc(.footnote))
                    .foregroundStyle(Palette.ink3)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
            ForEach(spec.rows, id: \.id) { row in
                if row.id != spec.rows.first?.id {
                    CCGroupDivider(inset: 12 + ExtensionRowMetrics.textLeading)
                } else if header {
                    CCGroupDivider()
                }
                let artifact = application ? nil : model.store.pluginLibrary?.plugins.first { $0.id == row.id }
                let iconRef: IndexIconRef? = if application {
                    applicationPreview == nil ? model.store.desktopCatalog.index?.apps.first(where: { $0.id == row.id })?.icon : nil
                } else {
                    preview == nil ? catalog.indexIcon(for: row.id) : nil
                }
                let indexIcon = PluginIcon.IndexIconSource(category: application ? .app : .plugin, ref: iconRef)
                let item: SidebarDestination = application ? .tab(.application) : .service(row.id)
                let target = catalog.targetAccount
                let installed = target.map { rt in
                    application ? model.desktopPresentation(for: rt).installed != nil
                        : model.sidebarServices(for: rt)?.contains { $0.id == row.id } == true
                } ?? false
                ExtensionsSheetRow(row: row, artifact: artifact, indexIcon: indexIcon,
                                   sidebar: installed ? target.map { rt in
                                       Binding(get: { model.sidebarVisible(item, in: rt) },
                                               set: { model.setSidebarVisibility($0, for: item, in: rt) })
                                   } : nil,
                                   fallback: PluginIcon.fallback(for: row.name, application: application), install: {
                    if application {
                        if let target = catalog.targetAccount, applications.hasCachedBundle {
                            _ = applications.handoffFirstInstall(for: target)
                        } else {
                            applications.install(target: catalog.targetAccount, sessionID: catalog.sheetSessionID)
                        }
                    } else if row.id == "magpie" && artifact?.source != .local {
                        confirmation = .installMagpie
                    } else {
                        catalog.install(row.id)
                    }
                }, remove: {
                    if application && row.action == .resumeRemoval { applications.remove() }
                    else { confirmation = .remove(row, application: application, account: application ? nil : catalog.targetAccount) }
                }, update: {
                    if application {
                        applications.handoffUpdate(for: target)
                        return
                    }
                    // A service update replaces the shared package even when no instance is running.
                    let replacement: LocalReplacement?
                    if case .replaceLocal = row.action {
                        guard let artifact, let approval = catalog.replacement(for: artifact) else { return }
                        replacement = approval
                    } else {
                        replacement = nil
                    }
                    confirmation = .update(row, replacement: replacement, running: catalog.isRunning(row.id))
                }, cancel: {
                    if application { applications.cancelDownload() } else { catalog.cancelDownload(row.id) }
                })
            }
        }
    }
}

private struct ExtensionsSheetRow: View {
    @EnvironmentObject private var model: AppModel
    var row: ExtensionsSheetSpec.Row
    var artifact: PluginLibrary.Entry?
    var indexIcon: PluginIcon.IndexIconSource?
    var sidebar: Binding<Bool>?
    var fallback: PluginIcon.Fallback
    var install: () -> Void
    var remove: () -> Void
    var update: () -> Void
    var cancel: () -> Void = {}

    private var displayName: String {
        fallback == .desktopApp && row.id == DesktopAppRules.appID ? DesktopAppUX.shortName : row.name
    }

    private var progress: String? {
        switch row.action {
        case .installing, .updating: row.actionTitle
        default: nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ExtensionRowMetrics.detailSpacing) {
            controls
            if let artifact {
                ServiceRollback(entry: artifact).id(artifact.sha256)
                    .padding(.leading, ExtensionRowMetrics.iconSlot + ExtensionRowMetrics.iconSpacing)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, ExtensionRowMetrics.verticalPadding)
    }

    private var controls: some View {
        HStack(alignment: .center, spacing: ExtensionRowMetrics.iconSpacing) {
            PluginIconView(name: row.name, artifact: artifact,
                           paths: model.store.paths, size: ExtensionRowMetrics.iconSlot,
                           fallback: fallback, indexIcon: indexIcon)
            VStack(alignment: .leading, spacing: ExtensionRowMetrics.titleSpacing) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(displayName)
                        .font(.cc(.emphasis, weight: .semibold)).foregroundStyle(Palette.ink)
                        .lineLimit(1).truncationMode(.tail)
                    if let badge = row.badge {
                        Text(badge).font(.cc(.caption)).foregroundStyle(Palette.ink3).fixedSize()
                    }
                }
                Text(row.detail)
                    .font(.cc(.footnote)).foregroundStyle(row.detailIsError ? Palette.red : Palette.ink2)
                    .lineLimit(row.action == .resumeRemoval ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                if row.secondaryActionTitle != nil, let sidebar { visibility(sidebar) }
                if let progress {
                    Text(progress).font(.cc(.footnote)).monospacedDigit()
                        .foregroundStyle(Palette.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if row.secondaryActionTitle == nil, let sidebar { visibility(sidebar) }
            action
        }
    }

    private func visibility(_ sidebar: Binding<Bool>) -> some View {
        Toggle("在侧栏显示", isOn: sidebar)
            .toggleStyle(.checkbox).controlSize(.small).fixedSize()
            .accessibilityLabel("在侧栏显示 " + displayName)
    }

    @ViewBuilder private var action: some View {
        switch row.action {
        case .install:
            Button("安装", action: install).buttonStyle(.cc)
        case .installDisabled(let reason):
            Button("安装") {}
                .buttonStyle(.cc)
                .disabled(true)
                .help(reason)
        case .remove, .resumeRemoval:
            Button(row.actionTitle, action: remove).buttonStyle(.cc)
        case .removeDisabled(let reason):
            Button("移除") {}
                .buttonStyle(.cc)
                .disabled(true)
                .help(reason)
        case .update, .replaceLocal, .updateApplication:
            HStack(spacing: 8) {
                if case .replaceLocal(true) = row.action {
                    Button("安装", action: install).buttonStyle(.cc)
                } else if row.secondaryActionTitle != nil {
                    Button("移除", action: remove).buttonStyle(.ccLinkQuiet)
                }
                Button(row.actionTitle, action: update).buttonStyle(.cc)
            }.fixedSize()
        case .unsupported:
            EmptyView()
        case .updateRequired:
            Button(row.actionTitle) {
                if model.updater.availability.isAvailable {
                    model.sheet = nil
                    model.checkForAppUpdates()
                } else {
                    model.sheet = .preferences
                    model.checkForAppUpdates()
                }
            }.buttonStyle(.cc)
        case .installing, .updating:
            let isUpdating: Bool = { if case .updating = row.action { return true }; return false }()
            Button("取消", action: cancel)
                .buttonStyle(.cc)
                .fixedSize()
                // Keep the sidebar checkbox out of the way of a second click.
                .disabled(row.isCancellingUpdate)
                .accessibilityLabel(row.isCancellingUpdate ? "\(displayName) \(row.actionTitle)"
                                    : "取消\(isUpdating ? "更新" : "下载") \(displayName)")
        case .removing:
            Text(row.actionTitle)
                .font(.cc(.footnote)).monospacedDigit().foregroundStyle(Palette.ink2)
                .fixedSize()
        }
    }
}

struct RollbackOffered: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() }
}

struct ServiceRollbackPrompt: View {
    let version: String
    let confirm: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(ServiceRollbackSpec.notice(version))
                .font(.cc(.footnote)).foregroundStyle(Palette.red)
                .fixedSize(horizontal: false, vertical: true)
            Button(ServiceRollbackSpec.action, action: confirm).buttonStyle(.ccLink).fixedSize()
        }
    }
}

/// Shared by the catalog, overview and provider detail. A different account may fail
/// while this view is open, even when the selected account is off.
struct ServiceRollback: View {
    @EnvironmentObject private var model: AppModel
    let entry: PluginLibrary.Entry
    @State private var failed = false
    @State private var record: PluginRollbackStore.Record?
    @State private var confirmation: PluginRollbackStore.Record?
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if busy {
                Text("正在回退…").font(.cc(.footnote))
            } else if failed, let record, record.matches(entry) {
                ServiceRollbackPrompt(version: record.previous.version) { confirmation = record }
                    .preference(key: RollbackOffered.self, value: true)
            }
            if let failure {
                Text(failure).font(.cc(.footnote)).foregroundStyle(Palette.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { failed = model.plugins.hasFailedInstance(entry) }
        .onReceive(model.anyChange) { failed = model.plugins.hasFailedInstance(entry) }
        .task(id: failed ? entry.sha256 : nil) {
            record = nil
            guard failed else { return }
            let candidate = await model.plugins.rollbackEntry(for: entry.id)
            if !Task.isCancelled { record = candidate }
        }
        .alert("回退 \(entry.name)？",
               isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { approved in
            Button("取消", role: .cancel) {}
            Button("回退", role: .destructive) {
                busy = true
                failure = nil
                Task {
                    defer { busy = false }
                    do { try await model.plugins.rollback(entry.id, confirmed: approved) }
                    catch PluginManager.UpdateFailure.rollbackUnavailable {
                        record = nil
                        failure = "旧版已失效，无法回退。"
                    } catch PluginManager.UpdateFailure.activeHostInterfaceUnavailable {
                        failure = "旧版不支持本机接入，请先断开本机 Claude Code 接入。"
                    } catch {
                        failure = "回退失败，请检查扩展状态后重试。"
                    }
                }
            }
        } message: { approved in
            Text(ServiceRollbackSpec.message(from: entry.version, to: approved.previous.version))
        }
    }
}

import AppKit
import CCHCore
import CryptoKit
import SwiftUI

/// 概览「扩展」 (docs/ux/README.md §11.3): below 文件夹访问, only while an extension is installed or the
/// library cannot be read. Each row keeps the run switch separate from host Claude Code activation.
struct ExtensionsCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    var serviceID: String?
    /// Snapshot tests pin the rows instead of projecting a live VM.
    var preview: Preview?
    var application: (name: String, spec: DesktopAppRowSpec)?
    @StateObject private var reads = ActivationReads()
    private var activation: HostActivationSnapshot? { reads.snapshot(for: rt.id) }

    /// Keep the last result through a refresh, but never across an account change.
    @MainActor
    final class ActivationReads: ObservableObject {
        private(set) var revision = 0
        private var watchedReference: PluginHostActivation.Reference?
        private var account: AccountID?
        @Published private var result: HostActivationSnapshot?
        private weak var observation: Observation?

        func snapshot(for id: AccountID) -> HostActivationSnapshot? {
            account == id ? result : nil
        }

        func select(_ id: AccountID?) {
            guard account != id else { return }
            account = id
            watchedReference = nil
            result = nil
            revision &+= 1
        }

        func refresh() {
            revision &+= 1
            observation?.request()
        }

        func accept(_ snapshot: HostActivationSnapshot, for id: AccountID, revision: Int) {
            guard revision == self.revision, account == id else { return }
            if result != snapshot { result = snapshot }
            // A transient lock failure must not tear down and re-register the watches.
            if snapshot.ownership != .unknown { watchedReference = snapshot.reference }
        }

        func observe(_ id: AccountID, in paths: CCHPaths, activation: PluginHostActivation,
                     read: () async -> HostActivationSnapshot) async {
            guard !Task.isCancelled else { return }
            select(id)
            let current = Observation()
            observation = current
            defer { current.stop() }
            func bindWatches() {
                current.update(in: paths, activation: activation, reference: watchedReference) { [weak self, weak current] in
                    guard let self, let current, self.observation === current else { return }
                    self.refresh()
                }
            }
            bindWatches()
            current.request()
            for await _ in current.changes {
                // Bound the burst from its first signal. Only the wakeup can be coalesced:
                // an explicit refresh or a target edit always invalidates an outstanding read.
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
                guard !Task.isCancelled, observation === current, account == id else { return }
                bindWatches()
                current.beginRead()
                let version = revision
                let snapshot: HostActivationSnapshot
                do { snapshot = try await ExtensionsCard.readActivation(read) } catch { return }
                guard !Task.isCancelled, observation === current else { return }
                // A newly created file has no previous inode to deliver a direct event.
                // Reconcile before publishing, even if the directory signal is still queued.
                bindWatches()
                let previous = watchedReference
                accept(snapshot, for: id, revision: version)
                if watchedReference != previous {
                    bindWatches()
                    current.request()
                }
            }
        }
    }

    enum Preview {
        case unreadable
        case rows([(name: String, spec: PluginRowSpec)])
    }

    /// Whether 概览 shows the card for service extensions or faults; 0 visible extensions leaves the overview unchanged.
    static func isShown(library: PluginLibrary?, settings: AccountPluginSettings.ReadResult, preview: Preview?) -> Bool {
        preview != nil || ExtensionsCardSpec.content(library: library, settings: settings) != .hidden
    }

    var body: some View {
        let account = preview == nil && content == .rows ? rt.id : nil
        Group {
            if let id = serviceID {
                VStack(alignment: .leading, spacing: 12) {
                    entries
                    if !model.sidebarVisible(.service(id), in: rt) || content == .unreadable {
                        Divider()
                        HStack {
                            Spacer()
                            management
                        }
                    }
                }
            } else {
                Card(label: ExtensionsCardSpec.title) {
                    management
                } content: {
                    entries
                }
            }
        }
        .task(id: account) {
            guard !Task.isCancelled else { return }
            guard let account else { reads.select(nil); return }
            let host = model.store.hostActivation
            let paths = model.store.paths
            await reads.observe(account, in: paths, activation: host) {
                await Task.detached(priority: .utility) {
                    HostPluginActivation.snapshot(host, in: paths)
                }.value
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reads.refresh() }
    }

    /// Unlocking an unchanged file produces no vnode event. Retry once, then offer manual retry.
    static func readActivation(_ read: () async -> HostActivationSnapshot) async throws -> HostActivationSnapshot {
        let first = await read()
        guard first.ownership == .unknown else { return first }
        try await Task.sleep(for: .milliseconds(200))
        return await read()
    }

    @ViewBuilder private var management: some View {
        if let id = serviceID, !model.sidebarVisible(.service(id), in: rt) {
            Button("在侧栏显示") { model.setSidebarVisibility(true, for: .service(id), in: rt) }
                .buttonStyle(.ccLink)
        }
        Button { _ = model.presentGlobalSheet(.extensions) } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.cc(.emphasis)).frame(width: 26, height: 26)
        }
        .buttonStyle(.ccLinkQuiet)
        .disabled(!model.canOpenExtensions)
        .accessibilityLabel(ExtensionsEntrySpec.title)
        .help(ExtensionsCardSpec.manageTitle)
    }

    private var entries: some View {
        VStack(spacing: 0) {
            if let application {
                DesktopExtensionRow(rt: rt, name: DesktopAppUX.shortName, spec: application.spec)
                if content == .unreadable || (content == .rows && !rows.isEmpty) {
                    Divider()
                }
            }
            switch content {
            case .unreadable:
                HStack {
                    Text(preview == nil ? ExtensionsCardSpec.unreadableText(library: model.store.pluginLibrary)
                         : ExtensionsCardSpec.libraryUnreadable)
                        .font(.cc(.footnote)).foregroundStyle(Palette.red)
                    Spacer()
                    Button("重试") { _ = try? model.plugins.list() }.buttonStyle(.ccLink)
                }
            case .rows:
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 {
                        Rectangle().fill(Palette.hairline).frame(height: 0.5)
                    }
                    ExtensionRow(rt: rt, id: row.id, name: row.name, entry: row.entry, spec: row.spec,
                                 activation: activation ?? .unknown, refresh: reads.refresh,
                                 detail: serviceID != nil,
                                 specAllowsOpening: serviceID == nil && preview == nil &&
                                     rt.lifecycleRefusal == nil && rt.plugins.settings != .unreadable &&
                                     row.entry?.state == .installed)
                }
            case .hidden:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var content: ExtensionsCardSpec.Content {
        if serviceID != nil, rt.plugins.settings == .unreadable { return .unreadable }
        switch preview {
        case .unreadable?: return .unreadable
        case .rows?: return .rows
        case nil: return ExtensionsCardSpec.content(library: model.store.pluginLibrary, settings: rt.plugins.settings)
        }
    }

    private var rows: [(id: String, name: String, entry: PluginLibrary.Entry?, spec: PluginRowSpec)] {
        if case .rows(let rows)? = preview {
            return rows.map { (id: $0.name, name: $0.name, entry: nil, spec: $0.spec) }
        }
        guard let library = model.store.pluginLibrary else { return [] }
        let activeAccountName = activation?.reference.flatMap { model.runtime($0.account)?.config.displayName }
        return ExtensionsCardSpec.visiblePlugins(in: library, settings: rt.plugins.settings)
            .filter { serviceID == nil || $0.id == serviceID }.map { entry in
            let facts = Self.facts(entry, rt: rt, activation: activation, activeAccountName: activeAccountName)
            return (id: entry.id, name: entry.name, entry: entry, spec: .derive(facts, name: entry.name))
        }
    }

    /// One set of inode watches per mounted card. Rebind replaced paths and only add
    /// or remove the account-specific files when the activation reference changes.
    @MainActor
    private final class Observation {
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        private var watches: [URL: (stat, DispatchSourceFileSystemObject)] = [:]
        private var pending = false

        func request() {
            guard !pending else { return }
            pending = true
            continuation.yield(())
        }

        func beginRead() { pending = false }

        func stop() {
            continuation.finish()
            for (_, source) in watches.values { source.cancel() }
        }

        func update(in paths: CCHPaths, activation: PluginHostActivation,
                    reference: PluginHostActivation.Reference?, invalidate: @escaping @MainActor () -> Void) {
            var files = [paths.pluginHostActivationFile]
            if let settings = activation.watchedSettingsFile { files.append(settings) }
            if let reference, let secret = paths.pluginSecret(reference.account, pluginID: reference.pluginID) {
                files += [secret, paths.accountPluginsFile(reference.account)]
            }
            var targets = Set([paths.root])
            for file in files {
                let parent = file.deletingLastPathComponent()
                targets.formUnion([file, parent, parent.deletingLastPathComponent()])
            }
            for (path, (identity, source)) in watches {
                var info = stat()
                if !targets.contains(path) || lstat(path.path, &info) != 0 ||
                    info.st_dev != identity.st_dev || info.st_ino != identity.st_ino {
                    source.cancel()
                    watches[path] = nil
                    if files.contains(path) { invalidate() }
                }
            }
            for path in targets where watches[path] == nil {
                let fd = open(path.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { continue }
                var identity = stat()
                guard fstat(fd, &identity) == 0 else { close(fd); continue }
                let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                    eventMask: [.write, .extend, .attrib, .rename, .delete, .revoke], queue: .main)
                // Registration closes the gap between open and arming. Directory writes
                // may be unrelated, so queue a follow-up without starving the current read.
                let direct = files.contains(path)
                if direct { invalidate() }
                source.setRegistrationHandler { [weak self] in self?.request() }
                source.setEventHandler { [weak self] in
                    if direct { invalidate() } else { self?.request() }
                }
                source.setCancelHandler { close(fd) }
                watches[path] = (identity, source)
                source.resume()
            }
        }
    }

    /// The live projection plus the account context its wording needs.
    static func facts(_ entry: PluginLibrary.Entry, rt: AccountRuntime,
                      activation: HostActivationSnapshot? = .absent,
                      activeAccountName: String? = nil) -> PluginRowSpec.Facts {
        let host = activation.map { HostPluginActivation.row($0, entry: entry, runtime: rt) }
        let active = activation?.ownership == .verified ? activation?.reference : nil
        let projection = rt.plugins.projection(entry)
        let guestReady = rt.plugins.supportsGuest == true
        let gate = rt.lifecycleRefusal
            ?? (rt.pluginBeingEdited == entry.id ? AccountTxn.Kind.configurePlugin.status : nil)
            ?? (rt.vmState == .stopping ? "正在关机…" : nil)
        let installed = entry.state == .installed
        let manifest = installed ? try? PluginArtifactStore.manifest(for: entry, in: rt.paths) : nil
        return .init(phase: projection.phase, enabled: projection.enabled, toggleAllowed: projection.toggleAllowed,
                     exportBanned: rt.plugins.startupBanned, gateReason: gate, hostDirect: rt.mode == .hostDirect,
                     vmStarting: rt.vmState == .starting, guestReady: guestReady,
                     connecting: guestReady && !rt.netConnected && !rt.pluginNetworkPaused,
                     port: projection.port, failureCode: projection.failureCode,
                     hostEligible: manifest.map { HostPluginActivation.canUse($0.http) } ?? false,
                     ownership: host?.ownership, runtimeAvailability: host?.runtimeAvailability ?? .unavailable,
                     hasRestoreRecord: host?.hasRestoreRecord == true && host?.reference != nil,
                     otherActiveAccount: active.flatMap { $0.account == rt.id ? nil : activeAccountName },
                     canAutoUpgrade: rt.canAutoUpgradeSystem)
    }
}

private struct DesktopExtensionRow: View {
    @EnvironmentObject var model: AppModel
    let rt: AccountRuntime
    let name: String
    let spec: DesktopAppRowSpec

    var body: some View {
        VStack(alignment: .leading, spacing: ExtensionRowMetrics.detailSpacing) {
            HStack(alignment: .center, spacing: ExtensionRowMetrics.iconSpacing) {
                PluginIconView(name: name, artifact: nil, paths: rt.paths, size: ExtensionRowMetrics.iconSlot,
                               fallback: .desktopApp,
                               indexIcon: .init(category: .app, ref: model.store.desktopCatalog.index?.apps.first(where: { $0.id == DesktopAppRules.appID })?.icon))
                VStack(alignment: .leading, spacing: ExtensionRowMetrics.titleSpacing) {
                    Text(name)
                        .font(.cc(.emphasis, weight: .semibold)).foregroundStyle(Palette.ink)
                        .lineLimit(1).truncationMode(.tail)
                    if !spec.text.isEmpty {
                        HStack(spacing: 5) {
                            if spec.text == "运行中" { StatusDot(color: Palette.green, size: 6) }
                            Text(spec.text).font(.cc(.footnote)).monospacedDigit()
                                .foregroundStyle(spec.red ? Palette.red : Palette.ink2)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .help(spec.help ?? "")
                        }
                    }
                }
                .frame(minHeight: ExtensionRowMetrics.iconSlot)
                Spacer(minLength: ExtensionRowMetrics.iconSpacing)
                HStack(spacing: 8) {
                    if spec.exit == .available {
                        exitButton
                    } else if spec.exit == .progress {
                        ProgressView().controlSize(.small).accessibilityLabel("正在退出 \(name)")
                    }
                    actions
                }
                .fixedSize()
            }
            if let note = spec.note {
                Text(note).font(.cc(.caption)).foregroundStyle(Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, ExtensionRowMetrics.textLeading)
            }
        }
        .padding(.vertical, ExtensionRowMetrics.verticalPadding)
        .frame(minHeight: 65)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var actions: some View {
        if let remedy = spec.remedy {
            if let secondary = spec.secondaryRemedy {
                remedyButton(secondary, quiet: true)
            }
            remedyButton(remedy, quiet: false)
        } else if spec.open == .chooseUpdate {
            Button("更新…") { model.requestDesktopOpen(rt) }.buttonStyle(.cc)
        } else if spec.open == .firstInstall {
            Button("安装并打开") { model.requestDesktopOpen(rt) }
                .buttonStyle(.cc)
                .accessibilityLabel("安装并打开 \(name)")
        } else if spec.open != .disabled {
            if spec.canUpdate {
                Button("更新…") { model.desktopCoordinator.requestDesktopUpdate(rt) }.buttonStyle(.ccLink)
            }
            DesktopAppOpenButton(name: name, spec: spec, overview: true) { model.requestDesktopOpen(rt) }
        }
    }

    @ViewBuilder private func remedyButton(_ remedy: DesktopAppRowSpec.Remedy, quiet: Bool) -> some View {
        if remedy == .bind {
            BindNetworkButton(rt: rt)
        } else {
            let button = Button(remedy.title) { model.performDesktopRemedy(remedy, for: rt) }
            if quiet {
                button.buttonStyle(.ccLinkQuiet)
            } else {
                button.buttonStyle(.cc)
            }
        }
    }

    private var exitButton: some View {
        Button("退出") { model.exitDesktop(rt) }.buttonStyle(.ccLink)
            .accessibilityLabel("退出 \(name)")
    }
}

private struct BindNetworkButton: View {
    @EnvironmentObject var model: AppModel
    let rt: AccountRuntime

    var body: some View {
        let refusal = rt.overview.disabledReason(.network)
        Button("绑定网络") { model.presentGlobalSheet(.replaceNode(rt)) }
            .buttonStyle(.ccLink)
            .disabled(refusal != nil)
            .help(refusal ?? "")
    }
}

private struct ExtensionRow: View {
    @Environment(\.providerPresentation) private var providers
    @EnvironmentObject var model: AppModel
    // A new proxy incident can change the diagnosis without changing the row spec.
    @ObservedObject var rt: AccountRuntime
    let id: String
    let name: String
    let entry: PluginLibrary.Entry?
    let spec: PluginRowSpec
    let activation: HostActivationSnapshot
    let refresh: () -> Void
    let detail: Bool
    let specAllowsOpening: Bool
    private var iconSize: CGFloat { detail ? 52 : ExtensionRowMetrics.iconSlot }
    @State private var feedback: String?
    @State private var feedbackReset: Task<Void, Never>?
    @State private var manualConfiguration: ExtensionsCard.ManualConfiguration?
    @State private var checkboxRevision = 0

    var body: some View {
        let statusText = feedback ?? providers?.display.title ?? spec.text
        let status = detail && providers == nil && feedback == nil && !spec.red && !statusText.isEmpty
            ? statusText + " · " + rt.config.displayName : statusText
        VStack(alignment: .leading, spacing: ExtensionRowMetrics.detailSpacing) {
            HStack(alignment: .center, spacing: ExtensionRowMetrics.iconSpacing) {
                PluginIconView(name: name, artifact: entry, paths: rt.paths, size: iconSize,
                               indexIcon: entry.flatMap { .init(category: .plugin, ref: model.plugins.indexIcon(for: $0.id)) })
                VStack(alignment: .leading, spacing: ExtensionRowMetrics.titleSpacing) {
                    Text(name)
                        .font(detail ? .title2.weight(.semibold) : .cc(.emphasis, weight: .semibold)).foregroundStyle(Palette.ink)
                        .lineLimit(1).truncationMode(.tail)
                    if !statusText.isEmpty {
                        HStack(spacing: 5) {
                            if statusText == "运行中" { StatusDot(color: Palette.green, size: 6) }
                            Text(status)
                                .font(.cc(.footnote)).foregroundStyle(spec.red && feedback == nil ? Palette.red : Palette.ink2)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .help(spec.help ?? "")
                        }
                    }
                }
                .frame(minHeight: ExtensionRowMetrics.iconSlot)
                Spacer(minLength: ExtensionRowMetrics.iconSpacing)
                HStack(spacing: 8) {
                    switch spec.remedy {
                    case .bind: BindNetworkButton(rt: rt)
                    case .restart: Button("重启") { model.restart(rt) }.buttonStyle(.ccLink)
                    case .upgrade: Button("重启更新") { model.restart(rt) }.buttonStyle(.ccLink)
                    case .retry:
                        Button("重试") {
                            Task {
                                guard model.runtime(rt.id) === rt, !model.isQuitting else { return }
                                do { try await rt.plugins.retry(id) }
                                catch { model.dialog = .error(PluginManager.errorMessage(error)) }
                            }
                        }
                        .buttonStyle(.ccLink)
                    case nil: EmptyView()
                    }
                    if let providers {
                        if let title = providers.display.actionTitle {
                            Button(title) {
                                if providers.display.environmentUnsupported { model.restart(rt) }
                                else { _ = model.presentGlobalSheet(.extensions) }
                            }.buttonStyle(.ccLink)
                        } else { ProviderRefresh(presentation: providers) }
                    }
                    if !spec.menu.isEmpty { overflow }
                    power
                    if specAllowsOpening {
                        Button("打开") { model.showService(id, in: rt) }
                            .buttonStyle(.overviewAction)
                            .accessibilityLabel("打开 " + name)
                    }
                }
                .fixedSize()
            }
            if let checkbox = spec.hostCheckbox {
                hostAction(checkbox)
                    .padding(.leading, iconSize + ExtensionRowMetrics.iconSpacing)
            }
            if detail, let providers {
                let source = rt.plugins.providerAccess()
                if entry == nil || (id == "magpie" && source?.matches(rt) == true) {
                    MagpieConsoleRow(rt: rt, console: rt.plugins.console, source: source, display: providers.display)
                        .padding(.leading, iconSize + ExtensionRowMetrics.iconSpacing)
                }
            }
            if let incident = rt.plugins.proxy.incident(id) {
                Text("最近一次 \(incident.status) · \(incident.time.formatted(date: .omitted, time: .standard)) · \(incident.stage.rawValue) · \(incident.reason.message)")
                    .font(.cc(.caption)).foregroundStyle(Palette.ink2)
                    .padding(.leading, iconSize + ExtensionRowMetrics.iconSpacing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, ExtensionRowMetrics.verticalPadding)
        .frame(minHeight: 65)
        .onDisappear { feedbackReset?.cancel() }
        .alert(manualConfiguration?.title ?? DialogsModifier.errorTitle, isPresented: Binding(
            get: { manualConfiguration != nil },
            set: { if !$0 { manualConfiguration = nil } }
        ), presenting: manualConfiguration) { configuration in
            Button("复制连接配置") { copyConfiguration(configuration) }
            Button("好", role: .cancel) {}
        } message: { configuration in
            Text(configuration.message)
        }
    }

    private func hostAction(_ checkbox: PluginRowSpec.HostCheckbox) -> some View {
        let testing = model.plugins.testing(id, in: rt.id)
        let blocked = providers?.display.blocks(checkbox) == true
        let hint = blocked ? "识别到供应商后可接入。" : PluginRowSpec.HostCheckbox.testNotice
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(
                    get: { checkbox.isOn },
                    set: { isOn in
                        let changed = isOn ? use() : stopUse()
                        // Reset the native control when no confirmed change will drive a new projection.
                        if !changed { checkboxRevision += 1 }
                    }
                )) {
                    Text(checkbox.actionTitle)
                        .font(.cc(.footnote))
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .disabled(!checkbox.isEnabled || testing || blocked)
                .help(checkbox.disabledReason ?? checkbox.otherAccountLabel ?? "")
                .accessibilityLabel(checkbox.accessibilityLabel)
                .accessibilityHint(blocked ? hint : "")
                .fixedSize()
                .id(checkboxRevision)
                if testing {
                    Text("正在测试…").font(.cc(.caption)).foregroundStyle(Palette.ink2)
                    Button("取消") { model.plugins.cancelUse() }.buttonStyle(.ccLink)
                } else if let status = checkbox.status {
                    Text(status)
                        .font(.cc(.caption))
                        .foregroundStyle(checkbox.guidance != nil ? Palette.amber : (checkbox.recovery == nil ? Palette.ink2 : Palette.red))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityHidden(true)
                }
                if checkbox.guidance == nil, let action = checkbox.recovery {
                    let recoveryButton = Button(action.rawValue) {
                        switch action {
                        case .disconnect, .restore: _ = stopUse()
                        case .check, .guide: break
                        case .retry: refresh()
                        }
                    }
                    .fixedSize()
                    .accessibilityLabel("\(action.rawValue) \(name) 本机接入")
                    if action == .disconnect {
                        recoveryButton.buttonStyle(.ccLinkQuiet)
                    } else {
                        recoveryButton.buttonStyle(.ccLink)
                    }
                }
            }
            if !checkbox.isOn && checkbox.isEnabled {
                Text(hint)
                    .font(.cc(.caption)).foregroundStyle(Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let guidance = checkbox.guidance {
                hostGuidanceBanner(guidance)
            }
        }
    }

    private func hostGuidanceBanner(_ guidance: PluginRowSpec.HostCheckbox.InlineGuidance) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.cc(.caption, weight: .semibold))
                .foregroundStyle(Palette.amber)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(guidance.text)
                    .font(.cc(.caption))
                    .foregroundStyle(Palette.natText)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button(guidance.actionTitle) {
                        performHostGuidanceAction(guidance.action)
                    }
                    .buttonStyle(.ccLink)
                    .padding(.leading, -5)
                    .controlSize(.small)
                    Button("重新检测") { refresh() }
                        .buttonStyle(.ccLinkQuiet)
                        .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.field, style: .continuous).fill(Palette.natBg))
        .hairlineBorder(RoundedRectangle(cornerRadius: Radius.field, style: .continuous), Palette.natBorder)
    }

    private func performHostGuidanceAction(_ action: PluginRowSpec.HostCheckbox.InlineGuidance.Action) {
        switch action {
        case .openSettings:
            let fm = FileManager.default
            if let settingsFile = model.store.hostActivation.watchedSettingsFile {
                if fm.fileExists(atPath: settingsFile.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([settingsFile])
                } else {
                    let parent = settingsFile.deletingLastPathComponent()
                    if fm.fileExists(atPath: parent.path) {
                        NSWorkspace.shared.open(parent)
                    } else {
                        model.showToast("未找到本机 Claude Code 设置文件")
                    }
                }
            }
        case .copyCommand:
            if CCCopyLink.copyText("cch plugin unuse") {
                model.showToast("已复制 cch plugin unuse")
            }
        }
    }

    private var overflow: some View {
        Menu {
            ForEach(spec.menu, id: \.self) { item in
                switch item {
                case .copyAddress:
                    Button(item.rawValue, action: copyAddress)
                case .copyToken:
                    Button(item.rawValue, action: copyToken)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.cc(.control, weight: .medium))
                .foregroundStyle(Palette.ink2)
                .frame(width: 22, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel("更多操作 \(name)")
        .help("更多操作")
    }

    private var power: some View {
        Toggle("", isOn: Binding(get: { spec.toggleOn }, set: setEnabled))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .lightSwitchOutline(isOn: spec.toggleOn)
            .accessibilityLabel("启动 \(name)")
            .disabled(!spec.toggleEnabled)
            .help(spec.toggleEnabled ? "在 \(rt.config.displayName) 中运行 \(name)" : (spec.help ?? spec.text))
    }

    private var selection: PluginAccountSelection { .init(accountFlag: rt.id.rawValue) }

    private func setEnabled(_ enabled: Bool) {
        guard !enabled, spec.hasRestoreRecord else {
            model.setPlugin(id, enabled: enabled, for: rt)
            return
        }
        Task {
            guard model.runtime(rt.id) === rt else { return }
            defer { refresh() }
            do {
                let result = try await model.plugins.disable(id, selection: selection)
                if let message = PluginRowSpec.disconnectionFeedback(result.hostRestore) { flash(message) }
            } catch {
                model.dialog = .error("停止扩展失败：\(PluginManager.errorMessage(error))")
            }
        }
    }

    /// `expected` is the local address the user confirmed; the write is refused again if it changed meanwhile.
    private func use(replacingLoopback expected: String? = nil) -> Bool {
        guard model.runtime(rt.id) === rt, model.canOpenExtensions, let entry else { return false }
        Task { await testAndConnect(entry, expected: expected) }
        return false
    }

    private func testAndConnect(_ entry: PluginLibrary.Entry, expected: String?) async {
        guard model.runtime(rt.id) === rt, !model.plugins.testing(id, in: rt.id) else { return }
        defer { refresh() }
        let active = activation.ownership == .verified ? activation.reference : nil
        let switchedFrom = active.flatMap { reference -> String? in
            guard reference.account != rt.id else { return nil }
            return model.runtime(reference.account)?.config.displayName
        }
        let facts = ExtensionsCard.facts(entry, rt: rt, activation: activation)
        guard let checkbox = PluginRowSpec.derive(facts, name: name).hostCheckbox,
              checkbox.isEnabled, !checkbox.isOn else { return }
        do {
            let result = try await model.plugins.use(id, selection: selection, replacingLoopback: expected)
            let feedback = HostConnectConfirmationSpec.feedback(switchedFrom: switchedFrom,
                                                                 backedUp: result.replacedLoopback != nil || !result.stashedKeys.isEmpty,
                                                                 modelAction: result.modelAction)
            flash(feedback.message, seconds: feedback.seconds)
        } catch is CancellationError {
            return
        } catch let failure as HostPluginActivation.UseFailure {
            if case .loopbackInUse(let currentAddress, _) = failure.reason {
                let spec = HostConnectConfirmationSpec(pluginName: name, currentAddress: currentAddress,
                                                        accountDisplayName: rt.config.displayName)
                model.sheet = .hostConnect(spec, entry, rt.paths, confirm: { _ = use(replacingLoopback: currentAddress) })
            } else if let configuration = ExtensionsCard.ManualConfiguration(failure: failure, rt: rt, id: id) {
                manualConfiguration = configuration
            } else {
                model.dialog = .error("使用扩展失败：\(failure.reason)")
            }
        } catch {
            model.dialog = .error("使用扩展失败：\(PluginManager.errorMessage(error))")
        }
    }

    private func stopUse() -> Bool {
        guard model.runtime(rt.id) === rt else { return false }
        defer { refresh() }
        do {
            // Match the row under the activation lock in case the CLI has changed the target.
            let result = try model.plugins.unuse { $0.account == rt.id && $0.pluginID == id }
            guard let message = PluginRowSpec.disconnectionFeedback(.success(result)) else { return false }
            flash(message)
            return true
        } catch {
            model.dialog = .error("断开接入失败：\(PluginManager.errorMessage(error))")
            return false
        }
    }

    private func copyAddress() {
        guard let address = spec.address,
              BackupPassphraseClipboard.copy(address, to: .general, marker: BackupPassphraseClipboard.pluginMarker) else { return }
        model.showToast("已复制地址")
    }

    /// The token goes through the private marker: never synced into an account, cleared after 60 seconds.
    private func copyToken() {
        guard let entry, rt.plugins.copyToken(for: entry) else { return }
        model.showToast("已复制令牌")
    }

    private func copyConfiguration(_ configuration: ExtensionsCard.ManualConfiguration) {
        guard configuration.copy(in: rt.paths) else {
            model.dialog = .error("复制连接配置失败：扩展连接信息已变更，请重试。")
            return
        }
        model.showToast("已复制连接配置")
    }

    private func flash(_ message: String, seconds: Double = 1.5) {
        feedbackReset?.cancel()
        feedback = message
        feedbackReset = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            feedback = nil
        }
    }
}

extension ExtensionsCard {
    /// Keep the token out of the manual fallback and recheck the credential before copying.
    struct ManualConfiguration {
        let title: String
        let message: String
        private let reference: PluginHostActivation.Reference
        private let port: UInt16
        private let tokenDigest: SHA256.Digest

        init?(failure: HostPluginActivation.UseFailure, rt: AccountRuntime, id: String) {
            guard let credential = try? PluginSecrets(paths: rt.paths).load(rt.id, plugin: id),
                  credential.hostPort == failure.port else { return nil }
            let base = PluginHostActivation.Key.baseURL.rawValue
            let manual = """
            也可复制连接配置手动设置：
            \(base)=http://127.0.0.1:\(credential.hostPort)
            ANTHROPIC_AUTH_TOKEN=<复制后粘贴>
            """
            switch failure.reason {
            case .conflict, .unsafeSettings:
                title = "无法自动设置 Claude Code"
                message = "\(failure.reason)\n\n\(manual)"
            default:
                return nil
            }
            port = credential.hostPort
            tokenDigest = SHA256.hash(data: Data(credential.token.utf8))
            reference = .init(account: rt.id, accountInstanceUUID: credential.accountInstanceUUID,
                              pluginID: id, tokenVersion: credential.tokenVersion)
        }

        @MainActor
        func copy(in paths: CCHPaths, to pasteboard: NSPasteboard = .general) -> Bool {
            guard case .available(let settings) = AccountPluginSettings.read(reference.account, in: paths),
                  settings.accountInstanceUUID == reference.accountInstanceUUID,
                  settings.plugins[reference.pluginID]?.enabled == true,
                  let credential = try? PluginSecrets(paths: paths).load(reference.account, plugin: reference.pluginID),
                  credential.accountInstanceUUID == reference.accountInstanceUUID,
                  credential.tokenVersion == reference.tokenVersion, credential.hostPort == port,
                  SHA256.hash(data: Data(credential.token.utf8)) == tokenDigest else { return false }
            return BackupPassphraseClipboard.copy("""
            ANTHROPIC_BASE_URL=http://127.0.0.1:\(port)
            ANTHROPIC_AUTH_TOKEN=\(credential.token)
            """, to: pasteboard, marker: BackupPassphraseClipboard.pluginMarker)
        }
    }
}

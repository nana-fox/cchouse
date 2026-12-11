import AppKit
import CCHCore
import CryptoKit
import SwiftUI

/// 概览「扩展」 (docs/ux/README.md §11.3): below 项目文件夹, only while an extension is installed or the
/// library cannot be read. Each row keeps the run switch separate from host Claude Code activation.
struct ExtensionsCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    /// Snapshot tests pin the rows instead of projecting a live VM.
    var preview: Preview?
    var application: (name: String, spec: DesktopAppRowSpec)?
    @State private var wrap = false
    @State private var active: PluginHostActivation.Reference?

    enum Preview {
        case unreadable
        case rows([(name: String, spec: PluginRowSpec)])
    }

    /// Whether 概览 shows the card at all; 0 extensions leaves the overview unchanged.
    static func isShown(library: PluginLibrary?, preview: Preview?) -> Bool {
        preview != nil || ExtensionsCardSpec.content(installedCount: library?.plugins.count) != .hidden
    }

    var body: some View {
        Card(label: ExtensionsCardSpec.title) {
            EmptyView()
        } content: {
            VStack(spacing: 0) {
                switch content {
                case .unreadable:
                    Text(ExtensionsCardSpec.libraryUnreadable)
                        .font(.cc(.footnote)).foregroundStyle(Palette.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .rows:
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
                        ExtensionRow(rt: rt, id: row.id, name: row.name, entry: row.entry, spec: row.spec, wrap: wrap)
                    }
                case .hidden:
                    EmptyView()
                }
                if let application {
                    if content != .hidden { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
                    DesktopExtensionRow(rt: rt, name: application.name, spec: application.spec,
                                        wrap: wrap)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: Bool.self) { $0.size.width < ExtensionsCardSpec.wrapWidth } action: { wrap = $0 }
        }
        .task(id: content) {
            if preview == nil, content == .rows {
                let store = model.store
                await Self.observeActivation(in: store.paths) {
                    active = Self.activeReference(in: store)
                }
            }
        }
    }

    private var content: ExtensionsCardSpec.Content {
        switch preview {
        case .unreadable?: return .unreadable
        case .rows?: return .rows
        case nil: return ExtensionsCardSpec.content(installedCount: model.store.pluginLibrary?.plugins.count)
        }
    }

    private var rows: [(id: String, name: String, entry: PluginLibrary.Entry?, spec: PluginRowSpec)] {
        if case .rows(let rows)? = preview {
            return rows.map { (id: $0.name, name: $0.name, entry: nil, spec: $0.spec) }
        }
        let activeAccountName = active.flatMap { model.runtime($0.account)?.config.displayName }
        return (model.store.pluginLibrary?.plugins ?? []).map { entry in
            let facts = Self.facts(entry, rt: rt, active: active, activeAccountName: activeAccountName)
            return (id: entry.id, name: entry.name, entry: entry, spec: .derive(facts, name: entry.name))
        }
    }

    /// CLI requests can create, replace or remove the activation record. Start at the nearest
    /// existing directory and move to the record's parent once the first use creates it.
    static func observeActivation(in paths: CCHPaths, refresh: () -> Void) async {
        let directories = [paths.pluginHostActivationDir, paths.secretsDir, paths.root]
        func watchDirectory() -> (fd: Int32, identity: stat)? {
            for directory in directories {
                let fd = open(directory.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
                guard fd >= 0 else { continue }
                var identity = stat()
                if fstat(fd, &identity) == 0 { return (fd, identity) }
                close(fd)
            }
            return nil
        }

        while !Task.isCancelled {
            guard let (fd, identity) = watchDirectory() else { refresh(); return }
            let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete])
            source.setRegistrationHandler { continuation.yield(()) }
            source.setEventHandler { continuation.yield(()) }
            source.setCancelHandler { close(fd) }
            continuation.onTermination = { _ in source.cancel() }
            source.resume()
            for await _ in changes {
                refresh()
                guard let current = watchDirectory() else { break }
                close(current.fd)
                if current.identity.st_dev != identity.st_dev || current.identity.st_ino != identity.st_ino { break }
            }
            source.cancel()
        }
    }

    static func activeReference(in store: AccountStore) -> PluginHostActivation.Reference? {
        try? store.hostActivation.active { HostPluginActivation.endpoint(for: $0, in: store.paths) }
    }

    /// The live projection plus the account context its wording needs.
    static func facts(_ entry: PluginLibrary.Entry, rt: AccountRuntime,
                      active: PluginHostActivation.Reference? = nil,
                      activeAccountName: String? = nil) -> PluginRowSpec.Facts {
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
                     hostActive: installed && active?.account == rt.id && active?.pluginID == entry.id,
                     otherActiveAccount: active.flatMap { $0.account == rt.id ? nil : (activeAccountName ?? $0.account.rawValue) })
    }
}

private struct DesktopExtensionRow: View {
    @EnvironmentObject var model: AppModel
    let rt: AccountRuntime
    let name: String
    let spec: DesktopAppRowSpec
    let wrap: Bool

    var body: some View {
        HStack(spacing: 10) {
            PluginIconView(name: name, artifact: nil, paths: rt.paths, size: 20)
            let layout = wrap ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                              : AnyLayout(HStackLayout(spacing: 12))
            layout {
                Text(name).font(.cc(.emphasis, weight: .semibold)).foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(spec.text).font(.cc(.footnote)).foregroundStyle(spec.red ? Palette.red : Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(spec.help ?? "")
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                DesktopAppOpenButton(name: name, spec: spec) { model.requestDesktopOpen(rt) }
                switch spec.exit {
                case .hidden:
                    EmptyView()
                case .progress:
                    ProgressView().controlSize(.small).accessibilityLabel("正在退出 \(name)")
                case .available, .disabled:
                    Button("退出") { model.exitDesktop(rt) }.buttonStyle(.ccLinkQuiet)
                        .disabled(spec.exit == .disabled)
                        .accessibilityLabel("退出 \(name)")
                        .help(spec.exit == .disabled ? "暂不可用。确认连接后重试，或关机。" : "")
                }
            }
            .fixedSize()
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .contain)
    }
}

private struct ExtensionRow: View {
    @EnvironmentObject var model: AppModel
    let rt: AccountRuntime
    let id: String
    let name: String
    let entry: PluginLibrary.Entry?
    let spec: PluginRowSpec
    let wrap: Bool
    @State private var feedback: String?
    @State private var feedbackReset: Task<Void, Never>?
    @State private var manualConfiguration: ExtensionsCard.ManualConfiguration?
    @State private var checkboxRevision = 0

    var body: some View {
        let textLayout = wrap ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                              : AnyLayout(HStackLayout(spacing: 10))
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                PluginIconView(name: name, artifact: entry, paths: rt.paths, size: 20)
                textLayout {
                    Text(name)
                        .font(.cc(.emphasis, weight: .semibold)).foregroundStyle(Palette.ink)
                        .lineLimit(1).truncationMode(.tail)
                    Text(feedback ?? spec.text)
                        .font(.cc(.footnote)).foregroundStyle(spec.red && feedback == nil ? Palette.red : Palette.ink2)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .help(spec.help ?? "")
                }
                Spacer(minLength: 0)
                HStack(spacing: 8) {
                    if !spec.menu.isEmpty { overflow }
                    power
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .frame(minHeight: 24)
            if let checkbox = spec.hostCheckbox {
                hostAction(checkbox)
                    .padding(.leading, 30)
            }
        }
        .padding(.vertical, 9)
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
        HStack(spacing: 8) {
            Toggle(PluginRowSpec.HostCheckbox.title, isOn: Binding(
                get: { checkbox.isOn },
                set: { isOn in
                    let changed = isOn ? use() : stopUse()
                    // Reset the native control when no confirmed change will drive a new projection.
                    if !changed { checkboxRevision += 1 }
                }
            ))
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .disabled(!checkbox.isEnabled)
            .help(checkbox.disabledReason ?? "")
            .id(checkboxRevision)
            if let otherAccount = checkbox.otherAccountLabel {
                Text(otherAccount)
                    .font(.cc(.caption))
                    .foregroundStyle(Palette.ink3)
                    .lineLimit(1)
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
            .accessibilityLabel("启动 \(name)")
            .disabled(!spec.toggleEnabled)
            .help(spec.toggleEnabled ? "在 \(rt.config.displayName) 中运行 \(name)" : (spec.help ?? spec.text))
    }

    private var selection: PluginAccountSelection { .init(accountFlag: rt.id.rawValue) }

    private func setEnabled(_ enabled: Bool) {
        guard !enabled, spec.hostCheckbox?.isOn == true else {
            model.setPlugin(id, enabled: enabled, for: rt)
            return
        }
        Task {
            guard model.runtime(rt.id) === rt else { return }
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
        let active = ExtensionsCard.activeReference(in: model.store)
        let switchedFrom = active.flatMap { reference -> String? in
            guard reference.account != rt.id else { return nil }
            return model.runtime(reference.account)?.config.displayName ?? reference.account.rawValue
        }
        let facts = ExtensionsCard.facts(entry, rt: rt, active: active)
        guard let checkbox = PluginRowSpec.derive(facts, name: name).hostCheckbox,
              checkbox.isEnabled, !checkbox.isOn else { return false }
        do {
            let result = try model.plugins.use(id, selection: selection, replacingLoopback: expected)
            let feedback = HostConnectConfirmationSpec.feedback(switchedFrom: switchedFrom,
                                                                 backedUp: result.replacedLoopback != nil || !result.stashedKeys.isEmpty)
            flash(feedback.message, seconds: feedback.seconds)
            return true
        } catch let failure as HostPluginActivation.UseFailure {
            if case .loopbackInUse(let currentAddress, let stashKeys) = failure.reason {
                let spec = HostConnectConfirmationSpec(pluginName: name, currentAddress: currentAddress,
                                                        accountDisplayName: rt.config.displayName, stashCount: stashKeys.count)
                model.sheet = .hostConnect(spec, entry, rt.paths, confirm: { _ = use(replacingLoopback: currentAddress) })
            } else if let configuration = ExtensionsCard.ManualConfiguration(failure: failure, rt: rt, id: id) {
                manualConfiguration = configuration
            } else {
                model.dialog = .error("使用扩展失败：\(failure.reason)")
            }
        } catch {
            model.dialog = .error("使用扩展失败：\(PluginManager.errorMessage(error))")
        }
        return false
    }

    private func stopUse() -> Bool {
        guard model.runtime(rt.id) === rt else { return false }
        do {
            // Match the row under the activation lock in case the CLI has changed the target.
            let result = try model.store.hostActivation.unuse { $0.account == rt.id && $0.pluginID == id }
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

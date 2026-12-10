import AppKit
import CCHCore
import SwiftUI

/// 概览「扩展」 (docs/ux/README.md §11.3): below 项目文件夹, only while an extension is installed or the
/// library cannot be read. One row per installed extension with its state and the one 启动 switch.
struct ExtensionsCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    /// Snapshot tests pin the rows instead of projecting a live VM.
    var preview: Preview?
    var application: (name: String, spec: DesktopAppRowSpec)?
    @State private var contentWidth: CGFloat = 640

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
                        .font(.system(size: 12)).foregroundStyle(Palette.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .rows:
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
                        ExtensionRow(rt: rt, id: row.id, name: row.name, entry: row.entry, spec: row.spec,
                                     wrap: contentWidth < ExtensionsCardSpec.wrapWidth)
                    }
                case .hidden:
                    EmptyView()
                }
                if let application {
                    if content != .hidden { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
                    DesktopExtensionRow(rt: rt, name: application.name, spec: application.spec,
                                        wrap: contentWidth < ExtensionsCardSpec.wrapWidth)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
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
        return (model.store.pluginLibrary?.plugins ?? []).map { entry in
            (id: entry.id, name: entry.name, entry: entry, spec: .derive(Self.facts(entry, rt: rt)))
        }
    }

    /// The live projection plus the account context its wording needs.
    static func facts(_ entry: PluginLibrary.Entry, rt: AccountRuntime) -> PluginRowSpec.Facts {
        let projection = rt.plugins.projection(entry)
        let guestReady = rt.plugins.supportsGuest == true
        let gate = rt.lifecycleRefusal
            ?? (rt.pluginBeingEdited == entry.id ? AccountTxn.Kind.configurePlugin.status : nil)
            ?? (rt.vmState == .stopping ? "正在关机…" : nil)
        return .init(phase: projection.phase, enabled: projection.enabled, toggleAllowed: projection.toggleAllowed,
                     exportBanned: rt.plugins.startupBanned, gateReason: gate, hostDirect: rt.mode == .hostDirect,
                     vmStarting: rt.vmState == .starting, guestReady: guestReady,
                     connecting: guestReady && !rt.netConnected && !rt.pluginNetworkPaused,
                     port: projection.port, failureCode: projection.failureCode)
    }
}

private struct DesktopExtensionRow: View {
    @EnvironmentObject var model: AppModel
    let rt: AccountRuntime
    let name: String
    let spec: DesktopAppRowSpec
    let wrap: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            let layout = wrap ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                              : AnyLayout(HStackLayout(spacing: 12))
            layout {
                Text(name).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(spec.text).font(.system(size: 12)).foregroundStyle(spec.red ? Palette.red : Palette.ink2)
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
                    Button("退出") { model.exitDesktop(rt) }.buttonStyle(.ccLink)
                        .disabled(spec.exit == .disabled)
                        .accessibilityLabel("退出 \(name)")
                        .help(spec.exit == .disabled ? "暂不可用。确认连接后重试，或关闭账号环境。" : "")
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
    @State private var copied: Copied?
    @State private var copyReset: Task<Void, Never>?

    private enum Copied { case address, token }

    var body: some View {
        HStack(alignment: wrap ? .top : .center, spacing: 12) {
            if wrap {
                VStack(alignment: .leading, spacing: 6) {
                    title
                    middle
                }
            } else {
                title
                middle
            }
            Spacer(minLength: 8)
            power
        }
        .padding(.vertical, 9)
        .onDisappear { copyReset?.cancel() }
    }

    private var title: some View {
        Text(name)
            .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Palette.ink)
            .lineLimit(1).truncationMode(.tail)
    }

    @ViewBuilder private var middle: some View {
        if let address = spec.address {
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Text(address)
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.ink)
                        .lineLimit(1).fixedSize()
                    Button(copied == .address ? "已复制" : "复制") { copyAddress(address) }
                        .buttonStyle(.ccLink)
                        .fixedSize()
                        .accessibilityLabel("复制地址")
                }
                HStack(spacing: 4) {
                    Text(PluginRowSpec.tokenMask)
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.ink2)
                        .lineLimit(1).fixedSize()
                        .accessibilityLabel("令牌已隐藏")
                    Button(copied == .token ? "已复制" : "复制") { copyToken() }
                        .buttonStyle(.ccLink)
                        .fixedSize()
                        .accessibilityLabel("复制令牌")
                }
            }
            // The port is never cut: the name truncates first.
            .layoutPriority(1)
        } else if let text = spec.text {
            Text(text)
                .font(.system(size: 12)).foregroundStyle(spec.red ? Palette.red : Palette.ink2)
                .lineLimit(1)
                .help(spec.help ?? "")
        }
    }

    private var power: some View {
        HStack(spacing: 6) {
            Text("启动").font(.system(size: 12)).foregroundStyle(Palette.ink2).fixedSize().accessibilityHidden(true)
            Toggle("", isOn: Binding(get: { spec.toggleOn }, set: { model.setPlugin(id, enabled: $0, for: rt) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .accessibilityLabel("启动 \(name)")
                .disabled(!spec.toggleEnabled)
        }
        .help(spec.toggleEnabled ? "" : (spec.help ?? spec.text ?? ""))
    }

    private func copyAddress(_ address: String) {
        guard BackupPassphraseClipboard.copy(address, to: .general, marker: BackupPassphraseClipboard.pluginMarker)
        else { return }
        flash(.address)
    }

    /// The token goes through the private marker: never synced into an account, cleared after 60 seconds.
    private func copyToken() {
        guard let entry, rt.plugins.copyToken(for: entry) else { return }
        flash(.token)
    }

    private func flash(_ which: Copied) {
        copyReset?.cancel()
        copied = which
        copyReset = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copied = nil
        }
    }
}

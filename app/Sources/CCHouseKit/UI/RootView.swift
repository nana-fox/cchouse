import AppKit
import CCHCore
import SwiftUI

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 206, ideal: 224, max: 270)
        } detail: {
            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.canvas)
        }
        .overlay(alignment: .top) { ToastView() }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .accountEntry(let mode, let prefill): AccountEntrySheet(model: model, mode: mode, prefill: prefill)
            case .replaceNode(let rt): NodeSheet(wizard: NodeWizard(model: model, kind: .replace(rt), prefill: nil))
            case .exportBackup(let rt): ExportBackupSheet(rt: rt)
            case .preferences: PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache)
            case .baseSetup: BaseSetupView(setup: model.baseSetup, inSheet: true)
            case .guide: GuideSheet()
            case .extensions:
                #if DEBUG
                ExtensionsSheet(catalog: model.extensionsCatalog, preview: model.extensionSheetPreview?.services,
                                applicationPreview: model.extensionSheetPreview?.applications)
                #else
                ExtensionsSheet(catalog: model.extensionsCatalog)
                #endif
            }
        }
        .modifier(DialogsModifier())
        .frame(minWidth: 940, minHeight: 600)
    }

    @ViewBuilder
    private var detailContent: some View {
        if let rt = model.selected {
            WorkspaceView(rt: rt).id(rt.id)
        } else if model.showsSetupPage {
            BaseSetupView(setup: model.baseSetup)
                .navigationTitle("cchouse")
                .navigationSubtitle("")
        } else {
            WelcomeView()
                .navigationTitle("cchouse")
                .navigationSubtitle("")
        }
    }
}

struct SidebarView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        List(selection: $model.selectedID) {
            Section("账号") {
                ForEach(model.runtimes) { rt in
                    SidebarRow(rt: rt)
                        .tag(rt.id)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button { model.newAccount() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus").font(.system(size: 12, weight: .medium))
                    Text("新建账号")
                }
            }
            .buttonStyle(SidebarAddButtonStyle())
            // Every account is cloned from the runtime environment: none can be created before it is ready.
            .disabled(!model.canCreateAccount)
            .help(model.newAccountHelp)
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
    }
}

struct SidebarRow: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        let active = model.selectedID == rt.id
        HStack(spacing: 10) {
            StatusDot(color: rt.workspaceStatusDot, size: 7.5, halo: active ? false : rt.workspaceStatusHalo,
                      ring: active ? Color.white.opacity(0.85) : nil)
                .frame(width: 12, height: 12)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(rt.config.displayName)
                        .font(.system(size: 13, weight: active ? .semibold : .medium))
                        .tracking(-0.1)
                        .lineLimit(1)
                    if model.showsDefaultControls, model.isDefault(rt) { DefaultPill() }
                }
                Text(rt.workspaceSidebarStatus)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .accessibilityLabel(Self.accessibilityLabel(name: rt.config.displayName, status: rt.workspaceSidebarStatus))
        .accessibilityAddTraits(Self.accessibilityTraits(active: active))
        .accessibilityIdentifier(Self.accessibilityIdentifier(rt.id))
        .contextMenu {
            let powerRefusal = PowerControlSpec.disabledReason(vmState: rt.vmState, lifecycleRefusal: rt.lifecycleRefusal)
            Button(PowerControlSpec.title(rt.vmState)) { model.powerToggle(rt) }
                .disabled(powerRefusal != nil)
            if let powerRefusal { Text(powerRefusal) }
            if model.showsDefaultControls, !model.isDefault(rt) { Button("设为默认") { model.setDefault(rt) } }
        }
    }

    static func accessibilityLabel(name: String, status: String) -> String { "\(name)，\(status)" }
    static func accessibilityTraits(active: Bool) -> AccessibilityTraits { active ? [.isButton, .isSelected] : [.isButton] }
    static func accessibilityIdentifier(_ id: AccountID) -> String { "sidebar.account.\(id.rawValue)" }
}

extension AccountRuntime {
    var startupStatusLabel: String? {
        if awaitingGuestStartup { return "正在启动…" }
        return guestStartupError == nil ? nil : "未响应"
    }

    var workspaceSidebarStatus: String {
        if let startupStatusLabel { return startupStatusLabel }
        // After guestd answers, the browser may still need the desktop overlay on this running VM.
        return vmState == .running && bootText != nil ? statusLabel : sidebarSubtitle
    }
    var workspaceToolbarStatus: String { startupStatusLabel ?? statusLabel }
    var workspaceStatusDot: Color { startupStatusLabel == nil ? dotColor : Palette.grayDot }
    var workspaceStatusHalo: Bool { startupStatusLabel == nil && dotHalo }

    func workspaceBootOverlay(for tab: AppModel.Tab) -> String? {
        if tab != .overview, let bootText { return bootText }
        return isResetting ? "正在重置…" : nil
    }
}

/// The one banner a workspace shows, most urgent first.
enum WorkspaceBanner: Equatable {
    case disconnect
    case startupError(String)
    case error(String)
    case oauth

    static func pick(disconnected: Bool, error: String?, oauthPending: Bool,
                     startupError: String? = nil) -> WorkspaceBanner? {
        if let startupError { return .startupError(startupError) }
        if disconnected { return .disconnect }
        if let error { return .error(error) }
        return oauthPending ? .oauth : nil
    }
}

/// One banner + tab content, for one account (the unified toolbar lives on NavigationSplitView detail).
struct WorkspaceView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        VStack(spacing: 0) {
            // At most one banner: 启动未确认 > 断开 > 错误 > 登录中.
            switch WorkspaceBanner.pick(disconnected: rt.showsDisconnect,
                                        error: rt.vmState == .stopped ? rt.lastError : nil,
                                        oauthPending: model.oauthPending == rt.id,
                                        startupError: rt.guestStartupError) {
            case .disconnect?:
                DisconnectBanner(rt: rt)
            case .startupError(let err)?:
                // The button is the hint: 关机, then start again.
                errorBanner(err) {
                    Button(PowerControlSpec.title(.running)) { model.powerToggle(rt) }.buttonStyle(.cc)
                        .disabled(PowerControlSpec.disabledReason(vmState: rt.vmState, lifecycleRefusal: rt.lifecycleRefusal) != nil)
                }
            case .error(let err)?:
                errorBanner(err) {
                    Button("好") { rt.lastError = nil }.buttonStyle(.cc)
                }
            case .oauth?:
                // Persistent for the whole OAuth round trip, on every tab (auto-switch → browser → terminal).
                OAuthBanner(rt: rt)
            case nil:
                EmptyView()
            }
            ZStack {
                let visibleTab = model.visibleTab
                switch visibleTab {
                case .overview: OverviewView(rt: rt)
                case .browser: BrowserView(rt: rt)
                case .terminal: TerminalTabView(rt: rt)
                case .application: DesktopAppWorkspace(rt: rt)
                }
                if let text = rt.workspaceBootOverlay(for: visibleTab) {
                    BootOverlay(text: text)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(rt.config.displayName)
        .navigationSubtitle(rt.workspaceToolbarStatus)
        .toolbar { workspaceToolbar }
        .task(id: model.capacityWarning(for: rt)) {
            if let warning = model.capacityWarning(for: rt) {
                await model.recheckDesktopCapacity(rt, warning: warning)
            }
        }
    }

    @ToolbarContentBuilder
    private var workspaceToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            WorkspaceTabPicker(tabs: model.visibleTabs, selection: Binding(
                get: { model.visibleTab },
                set: { tab in
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) { model.setTab(tab) }
                }
            ))
            .disabled(rt.lifecycleRefusal != nil)
        }

        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 6) {
                if model.showsDefaultControls, model.isDefault(rt) {
                    Image(systemName: "star.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.accent)
                        .help("cch claude 使用此账号")
                }
                let powerRefusal = PowerControlSpec.disabledReason(vmState: rt.vmState, lifecycleRefusal: rt.lifecycleRefusal)
                Toggle("", isOn: Binding(get: { rt.vmState == .running || rt.vmState == .starting },
                                         set: { _ in model.powerToggle(rt) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(Palette.green)
                    .labelsHidden()
                    .disabled(powerRefusal != nil)
                    .help(powerRefusal ?? PowerControlSpec.title(rt.vmState))
                    .accessibilityLabel(PowerControlSpec.title(rt.vmState))
            }
            .padding(.horizontal, 4)
        }

        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }

        ToolbarItem(placement: .primaryAction) {
            MoreMenu(rt: rt, inToolbar: true)
        }
    }

    private func errorBanner<Action: View>(_ error: String, @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 12) {
            Text(error).font(.system(size: 12.5)).foregroundStyle(Palette.dangerText)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            action()
        }
        .workspaceBanner(background: Palette.dangerBg, divider: Palette.dangerBorder)
    }
}

struct WorkspaceTabPicker: View {
    let tabs: [AppModel.Tab]
    @Binding var selection: AppModel.Tab

    var body: some View {
        Picker("", selection: $selection) {
            ForEach(tabs) { tab in Text(tab.title).tag(tab) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

struct ToolbarView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        let powerRefusal = PowerControlSpec.disabledReason(vmState: rt.vmState, lifecycleRefusal: rt.lifecycleRefusal)
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                Text(rt.config.displayName).font(.system(size: 15, weight: .semibold)).tracking(-0.2).lineLimit(1)
                HStack(spacing: 6) {
                    StatusDot(color: rt.workspaceStatusDot)
                    Text(rt.workspaceToolbarStatus).font(.system(size: 12, weight: .medium)).lineLimit(1)
                }
                .foregroundStyle(rt.showsDisconnect ? Palette.red : Palette.ink2)
            }
            .frame(minWidth: 185, alignment: .leading)

            Spacer(minLength: 0)
            LiquidGlassSegmentedControl(selection: Binding(get: { AppModel.visibleTab(model.tab, lifecycleRefusal: rt.lifecycleRefusal) }, set: { tab in
                withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) { model.setTab(tab) }
            }), tabs: AppModel.Tab.standard)
            .disabled(rt.lifecycleRefusal != nil)
            Spacer(minLength: 0)

            HStack(spacing: 8) {
                if model.showsDefaultControls, model.isDefault(rt) {
                    Image(systemName: "star.fill").font(.system(size: 10.5)).foregroundStyle(Palette.accent)
                        .help("cch claude 使用此账号")
                }
                Toggle("", isOn: Binding(get: { rt.vmState == .running || rt.vmState == .starting },
                                         set: { _ in model.powerToggle(rt) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(Palette.green)
                    .labelsHidden()
                    .disabled(powerRefusal != nil)
                    .help(powerRefusal ?? PowerControlSpec.title(rt.vmState))
                    .accessibilityLabel(PowerControlSpec.title(rt.vmState))
                MoreMenu(rt: rt, inToolbar: true)
            }
            .frame(minWidth: 210, alignment: .trailing)
        }
        .padding(.horizontal, 22)
        .frame(height: 52)
        .background(Palette.cardSurface.opacity(0.92))
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
    }
}

/// Liquid Glass capsule segmented control for the workspace tabs.
struct LiquidGlassSegmentedControl: View {
    @Binding var selection: AppModel.Tab
    var tabs: [AppModel.Tab] = AppModel.Tab.standard
    @Namespace private var tabNS
    @State private var hovered: AppModel.Tab?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                let active = selection == tab
                Button {
                    selection = tab
                } label: {
                    Text(tab.title)
                        .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                        .foregroundStyle(active || hovered == tab ? Palette.ink : Palette.ink2)
                        .padding(.horizontal, 18)
                        .frame(height: 27)
                        .background {
                            if active {
                                Capsule()
                                    .fill(Palette.cardSurface)
                                    .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 0.5))
                                    .shadow(color: Palette.hairline, radius: 3, x: 0, y: 1)
                                    .matchedGeometryEffect(id: "activeTab", in: tabNS)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { isOver in hovered = isOver ? tab : (hovered == tab ? nil : hovered) }
                .help("\(tab.title)（\(tab.shortcutLabel)）")
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .padding(3)
        .background(
            Capsule()
                .fill(Palette.segmentedTrack)
                .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 0.5))
        )
        .modifier(LiquidGlassCapsuleModifier())
    }
}

private struct LiquidGlassCapsuleModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 2) {
                content.glassEffect(.regular.interactive(), in: .capsule)
            }
        } else {
            content
        }
    }
}

/// The 5-row native Liquid Glass "…" menu matching `.dropdown.more-menu`.
struct MoreMenu: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    @State private var open = false
    var inToolbar = false
    var previewOpen = false
    var previewCLIInstalled: Bool?

    var body: some View {
        if previewOpen {
            menuContent
        } else {
            trigger
        }
    }

    private var trigger: some View {
        Menu {
            ForEach(Array(spec.entries.enumerated()), id: \.offset) { _, entry in
                switch entry {
                case .status(let text):
                    Text(text)
                case .separator:
                    Divider()
                case .item(let item):
                    Button(role: item.danger ? .destructive : nil) {
                        perform(item.action)
                    } label: {
                        Text(item.title)
                        if let subtitle = Self.menuSubtitle(for: item) {
                            Text(subtitle)
                        }
                    }
                    .disabled(!isEnabled(item))
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuIndicator(.hidden)
        .help("更多")
        .accessibilityLabel("更多")
    }

    static func menuSubtitle(for item: MoreMenuSpec.Item) -> String? {
        !item.isEnabled ? item.disabledReason : item.code
    }

    private var spec: MoreMenuSpec {
        .derive(vmState: rt.vmState, lifecycleRefusal: rt.lifecycleRefusal, operationStatus: rt.operation?.kind.status,
                cliInstalled: previewCLIInstalled ?? model.cliInstalled, attachCommand: rt.id.cliAttachCommand,
                showsDefaultControls: model.showsDefaultControls, isDefault: model.isDefault(rt),
                baseAvailable: model.baseAvailable, baseWorking: model.baseSetup.isWorking)
    }

    private var menuContent: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(spec.entries.enumerated()), id: \.offset) { _, entry in
                switch entry {
                case .status(let text):
                    Text(text)
                        .font(.system(size: 12)).foregroundStyle(Palette.ink3)
                        .lineLimit(2)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                case .separator:
                    Rectangle().fill(Palette.hairline2).frame(height: 0.5).padding(.horizontal, 8).padding(.vertical, 4)
                case .item(let item):
                    MoreMenuRow(title: item.title, code: item.code, danger: item.danger) {
                        open = false
                        perform(item.action)
                    }
                    .disabled(!isEnabled(item))
                    .help(item.disabledReason ?? item.code ?? "")
                }
            }
        }
        .padding(5)
        .frame(width: MoreMenuSpec.width)
    }

    private func perform(_ action: MoreMenuSpec.Action) {
        switch action {
        case .copyCommand: copy(rt.id.cliAttachCommand)
        case .setDefault: model.setDefault(rt)
        case .restart: model.restart(rt)
        case .exportBackup: model.sheet = .exportBackup(rt)
        case .reset: model.dialog = .reset(rt)
        case .extensions: model.showExtensions()
        case .delete: model.dialog = .delete(rt)
        }
    }

    private func isEnabled(_ item: MoreMenuSpec.Item) -> Bool {
        item.isEnabled && (item.action != .extensions || model.canOpenExtensions)
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        model.showToast("已复制 \(s.count > 28 ? String(s.prefix(28)) + "…" : s)")
    }
}

private struct MoreMenuRow: View {
    var title: String
    var code: String? = nil
    var danger = false
    var action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    var body: some View {
        let lit = hovered && isEnabled
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(lit ? .white : (!isEnabled ? Palette.ink3 : (danger ? Palette.red : Palette.ink)))
                Spacer(minLength: 8)
                if let code {
                    Text(code)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(lit ? Color.white.opacity(0.82) : Palette.ink3)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(lit ? (danger ? Palette.red : Palette.accent) : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

/// Same banner across 概览 / 浏览器 / 终端.
struct DisconnectBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        HStack(spacing: 12) {
            (Text(Self.title).bold().foregroundColor(Palette.dangerStrong)
             + Text(rt.reconnecting ? " · 重试中（\(max(rt.retryCount, 1))）" : ""))
                .help(rt.lastError ?? "")
            Spacer()
            HStack(spacing: 7) {
                Button("更换") { model.sheet = .replaceNode(rt) }.buttonStyle(.cc)
                Button("重试") { rt.reconnectNow() }.buttonStyle(.ccPrimary)
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(Palette.dangerText)
        .workspaceBanner(background: Palette.dangerBg, divider: Palette.dangerBorder)
    }

    /// Same words as the sidebar and toolbar's 已暂停联网 (docs/ux/README.md §9).
    static let title = "代理已断开，" + AccountPhase.pausedDisconnected.label
}

struct OAuthBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.mini)
            Text(model.tab == .browser ? "请在下方完成授权" : "等待浏览器授权…")
            Spacer()
            if model.tab != .browser { Button("去授权") { model.setTab(.browser) }.buttonStyle(CCLinkButtonStyle(tint: Palette.infoText)) }
            Button("取消") { model.cancelOAuth() }.buttonStyle(.cc)
        }
        .font(.system(size: 12.5))
        .foregroundStyle(Palette.infoText)
        .workspaceBanner(background: Palette.infoBg, divider: Palette.infoBorder)
    }
}

extension View {
    /// Every workspace banner: 22pt sides, 9pt top and bottom, a hairline underneath.
    func workspaceBanner(background: Color, divider: Color) -> some View {
        padding(.horizontal, 22).padding(.vertical, 9)
            .background(background)
            .overlay(alignment: .bottom) { Rectangle().fill(divider).frame(height: 0.5) }
    }
}

struct BootOverlay: View {
    var text: String
    var body: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text).font(.system(size: 13)).foregroundStyle(Palette.ink2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial)
    }
}

struct ToastView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if let t = model.toast {
            HStack(spacing: 10) {
                Text(t.message)
                if let undo = t.undo {
                    Button("撤销") { undo(); }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 9).padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                }
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Capsule().fill(Color(red: 24 / 255, green: 24 / 255, blue: 27 / 255).opacity(0.9)))
            .padding(.top, 12)
            .transition(.move(edge: .top).combined(with: .opacity))
            .id(t.id)
        }
    }
}

/// Empty state: 3-slide beginner onboarding card with 从备份恢复… and 新建账号.
struct WelcomeView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        OnboardingCardContainer {
            OnboardingGuide(selection: $model.onboardingSlide, surface: .welcome)

            Rectangle()
                .fill(Palette.hairline)
                .frame(height: 0.5)
                .padding(.vertical, 16)

            HStack(spacing: 10) {
                Button(OnboardingSpec.restoreTitle) {
                    model.restoreBackup()
                }
                .buttonStyle(.cc)
                .disabled(!model.canCreateAccount)
                .help(model.restoreBackupHelp)

                Spacer()

                Button {
                    model.newAccount()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus").font(.system(size: 11.5, weight: .semibold))
                        Text(OnboardingSpec.newAccountTitle)
                    }
                }
                .buttonStyle(.ccPrimary)
                .disabled(!model.canCreateAccount)
                .help(model.newAccountHelp)
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}

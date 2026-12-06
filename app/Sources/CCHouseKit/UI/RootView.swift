import AppKit
import CCHCore
import SwiftUI

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            SidebarView()
            Group {
                if let rt = model.selected {
                    WorkspaceView(rt: rt).id(rt.id)
                } else if model.showsSetupPage {
                    BaseSetupView(setup: model.baseSetup)
                } else {
                    WelcomeView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.white)
        }
        .overlay(alignment: .top) { ToastView() }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .accountEntry(let mode, let prefill): AccountEntrySheet(model: model, mode: mode, prefill: prefill)
            case .replaceNode(let rt): NodeSheet(wizard: NodeWizard(model: model, kind: .replace(rt), prefill: nil))
            case .exportBackup(let rt): ExportBackupSheet(rt: rt)
            case .preferences: PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache)
            case .baseSetup: BaseSetupView(setup: model.baseSetup, inSheet: true)
            }
        }
        .modifier(DialogsModifier())
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 940, minHeight: 600)
    }
}

struct SidebarView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text("cchouse")
                    .font(.system(size: 12.5, weight: .semibold))
                    .tracking(-0.1)
                    .foregroundStyle(Palette.ink2.opacity(0.85))
                Spacer(minLength: 0)
            }
            .padding(.leading, 72)
            .padding(.trailing, 6)
            .frame(height: 16)
            .padding(.bottom, 18)
            // No 「暂无账号」 placeholder: the welcome page beside it already says so.
            ScrollView {
                VStack(spacing: 3) {
                    ForEach(model.runtimes) { rt in SidebarRow(rt: rt) }
                }
            }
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
            .padding(.top, 10)
        }
        .padding(.top, 11).padding(.horizontal, 10).padding(.bottom, 12)
        .frame(width: 212)
        .background(Palette.sidebar)
        .background(SidebarVibrancy())
        .overlay(alignment: .trailing) { Rectangle().fill(Palette.hairline).frame(width: 0.5) }
    }
}

struct SidebarRow: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    @State private var hover = false

    var body: some View {
        let active = model.selectedID == rt.id
        // A real button (Issue #10): VoiceOver / accessibility clients see one switch control per account.
        Button { model.selectedID = rt.id } label: { label(active: active) }
            .buttonStyle(.plain)
            .accessibilityLabel(Self.accessibilityLabel(name: rt.config.displayName, status: rt.workspaceSidebarStatus))
            .accessibilityAddTraits(Self.accessibilityTraits(active: active))
            .accessibilityIdentifier(Self.accessibilityIdentifier(rt.id))
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.12), value: hover)
            .animation(.easeOut(duration: 0.12), value: active)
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

    private func label(active: Bool) -> some View {
        HStack(spacing: 10) {
            StatusDot(color: rt.workspaceStatusDot, size: 7.5, halo: rt.workspaceStatusHalo)
                .frame(width: 12, height: 12)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(rt.config.displayName)
                        .font(.system(size: 13, weight: active ? .semibold : .medium))
                        .tracking(-0.1)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                    if model.showsDefaultControls, model.isDefault(rt) { DefaultPill() }
                }
                Text(rt.workspaceSidebarStatus)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Palette.ink2)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 8.5)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(active ? Color.white.opacity(0.76) : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(hover ? 0.045 : 0))
                .shadow(color: active ? Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.05) : .clear, radius: 2, x: 0, y: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(active ? Palette.hairline : .clear, lineWidth: 0.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

extension AccountRuntime {
    var startupStatusLabel: String? {
        if awaitingGuestStartup { return "正在启动…" }
        return guestStartupError == nil ? nil : "启动未确认"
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

/// Toolbar + one banner + tab content, for one account.
struct WorkspaceView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        VStack(spacing: 0) {
            ToolbarView(rt: rt)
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
                let visibleTab = AppModel.visibleTab(model.tab, lifecycleRefusal: rt.lifecycleRefusal)
                switch visibleTab {
                case .overview: OverviewView(rt: rt)
                case .browser: BrowserView(rt: rt)
                case .terminal: TerminalTabView(rt: rt)
                }
                if let text = rt.workspaceBootOverlay(for: visibleTab) {
                    BootOverlay(text: text)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func errorBanner<Action: View>(_ error: String, @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 12) {
            Text(error).font(.system(size: 12.5)).foregroundStyle(Color(hex: 0x991B1B))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            action()
        }
        .workspaceBanner(background: Color(hex: 0xFEF2F2), divider: Color(hex: 0xFECACA))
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
            }))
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
                MoreMenu(rt: rt)
            }
            .frame(minWidth: 210, alignment: .trailing)
        }
        .padding(.horizontal, 22)
        .frame(height: 52)
        .background(Color.white.opacity(0.92))
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
    }
}

/// Liquid Glass capsule segmented control for the workspace tabs.
struct LiquidGlassSegmentedControl: View {
    @Binding var selection: AppModel.Tab
    @Namespace private var tabNS
    @State private var hovered: AppModel.Tab?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(AppModel.Tab.allCases) { tab in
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
                                    .fill(Color.white)
                                    .overlay(Capsule().strokeBorder(Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.07), lineWidth: 0.5))
                                    .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.10), radius: 3, x: 0, y: 1)
                                    .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.04), radius: 1, x: 0, y: 0.5)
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
                .overlay(Capsule().strokeBorder(Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.05), lineWidth: 0.5))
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
        Button { open.toggle() } label: {
            Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium))
        }
        .buttonStyle(IconButtonStyle(active: open))
        .help("更多")
        .accessibilityLabel("更多")
        .popover(isPresented: $open, arrowEdge: .bottom) { menuContent }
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
                    .disabled(!item.isEnabled)
                    .help(item.disabledReason ?? item.code ?? "")
                }
            }
        }
        .padding(5)
        .frame(width: MoreMenuSpec.width)
        .environment(\.colorScheme, .light)
    }

    private func perform(_ action: MoreMenuSpec.Action) {
        switch action {
        case .copyCommand: copy(rt.id.cliAttachCommand)
        case .setDefault: model.setDefault(rt)
        case .restart: model.restart(rt)
        case .exportBackup: model.sheet = .exportBackup(rt)
        case .reset: model.dialog = .reset(rt)
        case .delete: model.dialog = .delete(rt)
        }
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
            (Text(Self.title).bold().foregroundColor(Color(hex: 0x7F1D1D))
             + Text(rt.reconnecting ? " · 重试中（\(max(rt.retryCount, 1))）" : ""))
                .help(rt.lastError ?? "")
            Spacer()
            HStack(spacing: 7) {
                Button("更换") { model.sheet = .replaceNode(rt) }.buttonStyle(.cc)
                Button("重试") { rt.reconnectNow() }.buttonStyle(.ccPrimary)
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(Color(hex: 0x991B1B))
        .workspaceBanner(background: Color(hex: 0xFEF2F2), divider: Color(hex: 0xFECACA))
    }

    /// Same words as the sidebar and toolbar's 已暂停联网 (docs/ux/README.md §9).
    static let title = "节点已断开，" + AccountPhase.pausedDisconnected.label
}

struct OAuthBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.mini)
            Text(model.tab == .browser ? "请在下方完成授权" : "等待浏览器授权…")
            Spacer()
            if model.tab != .browser { Button("去授权") { model.setTab(.browser) }.buttonStyle(CCLinkButtonStyle(tint: Color(hex: 0x1E40AF))) }
            Button("取消") { model.cancelOAuth() }.buttonStyle(.cc)
        }
        .font(.system(size: 12.5))
        .foregroundStyle(Color(hex: 0x1E40AF))
        .workspaceBanner(background: Color(hex: 0xEFF6FF), divider: Color(hex: 0xBFDBFE))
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
        .background(Color.white.opacity(0.85))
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

/// Empty state: icon, 「还没有账号」 and the same 新建账号 as the sidebar.
struct WelcomeView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: 0x2B8FFF), Color(hex: 0x0066D6)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .shadow(color: Palette.accent.opacity(0.24), radius: 8, x: 0, y: 4)
                Image(systemName: "house.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 42, height: 42)
            .padding(.bottom, 18)

            Text("还没有账号")
                .font(.system(size: 20, weight: .semibold))
                .tracking(-0.35)
                .foregroundStyle(Palette.ink)
                .padding(.bottom, 20)

            Button { model.newAccount() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus").font(.system(size: 12.5, weight: .semibold))
                    Text("新建账号")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(CCButtonStyle(kind: .primary, large: true))
            .disabled(!model.canCreateAccount)
            .help(model.newAccountHelp)
        }
        .padding(30)
        .frame(width: 420)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white)
                .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.03), radius: 2, x: 0, y: 1)
                .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.06), radius: 14, x: 0, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: 0.5)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.canvas)
    }
}

/// Behind-window sidebar blur (the design's translucent `--sidebar`), always in the light appearance.
struct SidebarVibrancy: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .sidebar
        v.blendingMode = .behindWindow
        v.state = .followsWindowActiveState
        v.appearance = NSAppearance(named: .aqua)
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

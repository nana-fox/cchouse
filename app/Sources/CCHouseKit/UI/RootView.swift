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
                    BaseSetupView(setup: model.baseSetup, claudeCache: model.claudeCache)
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
            case .newAccount(let prefill): NodeSheet(wizard: NodeWizard(model: model, kind: .new, prefill: prefill))
            case .replaceNode(let rt): NodeSheet(wizard: NodeWizard(model: model, kind: .replace(rt), prefill: nil))
            case .addFolder(let rt): FolderAddSheet(rt: rt)
            case .preferences: PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache)
            case .baseSetup: BaseSetupView(setup: model.baseSetup, claudeCache: model.claudeCache, inSheet: true)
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
            if model.runtimes.isEmpty {
                VStack {
                    Spacer()
                    Text("暂无账号")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.ink3)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(model.runtimes) { rt in SidebarRow(rt: rt) }
                    }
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
            .help(model.canCreateAccount ? "新建账号（⌘N）" : "请先准备运行环境")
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
            .accessibilityLabel(Self.accessibilityLabel(name: rt.config.displayName, status: rt.sidebarSubtitle))
            .accessibilityAddTraits(Self.accessibilityTraits(active: active))
            .accessibilityIdentifier(Self.accessibilityIdentifier(rt.id))
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.12), value: hover)
            .animation(.easeOut(duration: 0.12), value: active)
            .contextMenu {
                Button(rt.vmState == .stopped ? "启动" : "关机") { model.powerToggle(rt) }
                Button("打开浏览器") { model.selectedID = rt.id; model.setTab(.browser) }
                if model.showsDefaultControls, !model.isDefault(rt) { Button("设为默认账号") { model.setDefault(rt) } }
            }
    }

    static func accessibilityLabel(name: String, status: String) -> String { "\(name)，\(status)" }
    static func accessibilityTraits(active: Bool) -> AccessibilityTraits { active ? [.isButton, .isSelected] : [.isButton] }
    static func accessibilityIdentifier(_ id: AccountID) -> String { "sidebar.account.\(id.rawValue)" }

    private func label(active: Bool) -> some View {
        HStack(spacing: 10) {
            StatusDot(color: rt.dotColor, size: 7.5, halo: rt.dotHalo)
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
                Text(rt.sidebarSubtitle)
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

/// Toolbar + unified banners + tab content, for one account.
struct WorkspaceView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        VStack(spacing: 0) {
            ToolbarView(rt: rt)
            if rt.showsDisconnect {
                DisconnectBanner(rt: rt)
            }
            if !rt.showsDisconnect, model.oauthPending == rt.id || model.oauthDone == rt.id {
                // Persistent for the whole OAuth round trip, on every tab (auto-switch → browser → terminal).
                OAuthBanner(rt: rt)
            }
            if let err = rt.lastError, !rt.showsDisconnect, rt.vmState == .stopped {
                HStack {
                    Text(err).font(.system(size: 12.5)).foregroundStyle(Color(hex: 0x991B1B))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("知道了") { rt.lastError = nil }.buttonStyle(.ccGhost)
                }
                .padding(.horizontal, 22).padding(.vertical, 8)
                .background(Color(hex: 0xFEF2F2))
            }
            ZStack {
                switch model.tab {
                case .overview: OverviewView(rt: rt)
                case .browser: BrowserView(rt: rt)
                case .terminal: TerminalTabView(rt: rt)
                }
                if model.tab != .overview, let text = rt.bootText ?? (model.resetting == rt.id ? "正在重置…" : nil) {
                    BootOverlay(text: text)
                } else if model.resetting == rt.id {
                    BootOverlay(text: "正在重置…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct ToolbarView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                Text(rt.config.displayName).font(.system(size: 15, weight: .semibold)).tracking(-0.2).lineLimit(1)
                HStack(spacing: 6) {
                    StatusDot(color: rt.dotColor)
                    Text(rt.statusLabel).font(.system(size: 12, weight: .medium)).lineLimit(1)
                }
                .foregroundStyle(rt.showsDisconnect ? Palette.red : Palette.ink2)
            }
            .frame(minWidth: 185, alignment: .leading)

            Spacer(minLength: 0)
            LiquidGlassSegmentedControl(selection: Binding(get: { model.tab }, set: { tab in
                withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) { model.setTab(tab) }
            }))
            Spacer(minLength: 0)

            HStack(spacing: 8) {
                if model.showsDefaultControls { DefaultTagButton(rt: rt) }
                Toggle("", isOn: Binding(get: { rt.vmState == .running || rt.vmState == .starting },
                                         set: { _ in model.powerToggle(rt) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(Palette.green)
                    .labelsHidden()
                    .disabled(rt.vmState == .stopping || model.resetting == rt.id)
                    .help(rt.vmState == .stopped ? "启动" : "关机")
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

/// Liquid Glass capsule segmented control matching `.tabs` in docs/design-demo.html.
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
            }
        }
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

    var body: some View {
        Button { open.toggle() } label: {
            Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium))
        }
        .buttonStyle(IconButtonStyle(active: open))
        .help("更多")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 1) {
                if model.cliInstalled {
                    MoreMenuRow(title: "复制终端命令", code: "cch \(rt.id.rawValue)") {
                        open = false
                        copy("cch \(rt.id)")
                    }
                    Rectangle().fill(Palette.hairline2).frame(height: 0.5).padding(.horizontal, 8).padding(.vertical, 4)
                }
                if model.showsDefaultControls, !model.isDefault(rt) {
                    MoreMenuRow(title: "设为默认账号", code: "cch claude") {
                        open = false
                        model.setDefault(rt)
                    }
                }
                if rt.vmState == .running {
                    MoreMenuRow(title: "重启") {
                        open = false
                        model.restart(rt)
                    }
                }
                if model.upgradeAvailable(rt) {
                    MoreMenuRow(title: "升级环境（保留 Claude Code 登录态）…") {
                        open = false
                        model.dialog = .upgrade(rt)
                    }
                }
                MoreMenuRow(title: "重置环境…") {
                    open = false
                    model.dialog = .reset(rt)
                }
                Rectangle().fill(Palette.hairline2).frame(height: 0.5).padding(.horizontal, 8).padding(.vertical, 4)
                MoreMenuRow(title: "删除账号…", danger: true) {
                    open = false
                    model.dialog = .delete(rt)
                }
            }
            .padding(5)
            .frame(width: 232)
            .environment(\.colorScheme, .light)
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
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(hovered ? .white : (danger ? Palette.red : Palette.ink))
                Spacer(minLength: 8)
                if let code {
                    Text(code)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(hovered ? Color.white.opacity(0.82) : Palette.ink3)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovered ? (danger ? Palette.red : Palette.accent) : .clear)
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
            VStack(alignment: .leading, spacing: 2) {
                (Text("节点已断开").bold().foregroundColor(Color(hex: 0x7F1D1D))
                 + Text(" · \(rt.config.displayName) 已暂停联网\(rt.reconnecting ? "，正在重试（第 \(max(rt.retryCount, 1)) 次）" : "")"))
                if let e = rt.lastError { Text(e).font(.system(size: 11.5)).opacity(0.8).lineLimit(1) }
            }
            Spacer()
            HStack(spacing: 7) {
                Button("重试") { rt.reconnectNow() }.buttonStyle(.ccPrimary)
                Button("更换") { model.sheet = .replaceNode(rt) }.buttonStyle(.cc)
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(Color(hex: 0x991B1B))
        .padding(.horizontal, 22).padding(.vertical, 9)
        .background(Color(hex: 0xFEF2F2))
        .overlay(alignment: .bottom) { Rectangle().fill(Color(hex: 0xFECACA)).frame(height: 0.5) }
    }
}

/// `.default-tag-btn`: 「设为默认」 (hover → accent) or the is-def state (★ 默认).
struct DefaultTagButton: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    @State private var hovered = false

    var body: some View {
        let isDef = model.isDefault(rt)
        Group {
            if isDef {
                HStack(spacing: 4) {
                    Image(systemName: "star").font(.system(size: 9.5, weight: .semibold))
                    Text("默认")
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.accent)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(Capsule().fill(Palette.accentSoft))
                .help("在你的 Mac 终端里运行 cch claude 时使用这个账号")
            } else {
                Button { model.setDefault(rt) } label: {
                    Text("设为默认")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(hovered ? Palette.accent : Palette.ink2)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background(Capsule().fill(hovered ? Palette.accentSoft : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.03)))
                        .overlay(Capsule().strokeBorder(hovered ? Palette.accent.opacity(0.20) : Palette.hairline, lineWidth: 0.5))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 }
                .animation(.easeOut(duration: 0.12), value: hovered)
                .help("在你的 Mac 终端里运行 cch claude 时使用这个账号")
            }
        }
        .fixedSize()
    }
}

struct OAuthBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        HStack(spacing: 8) {
            if model.oauthDone == rt.id {
                Image(systemName: "checkmark.circle.fill")
                Text(rt.config.displayName).bold() + Text(" 已登录，已自动切回终端")
                Spacer()
            } else {
                ProgressView().controlSize(.mini)
                Text("正在为终端登录 ") + Text(rt.config.displayName).bold()
                    + Text(model.tab == .browser ? "：请在下方浏览器完成授权，完成后自动切回终端" : "：授权页已在「浏览器」打开，完成后自动切回终端")
                Spacer()
                if model.tab != .browser { Button("去授权") { model.setTab(.browser) }.buttonStyle(CCButtonStyle(kind: .ghost, tint: Color(hex: 0x1E40AF))) }
                Button("取消") { model.cancelOAuth() }.buttonStyle(CCButtonStyle(kind: .ghost, tint: Color(hex: 0x1E40AF)))
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(Color(hex: 0x1E40AF))
        .padding(.horizontal, 22).padding(.vertical, 9)
        .background(Color(hex: 0xEFF6FF))
        .overlay(alignment: .bottom) { Rectangle().fill(Color(hex: 0xBFDBFE)).frame(height: 0.5) }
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

/// Unified empty state: clean welcome card that launches the same full account wizard
/// (account name + single-hop / two-hop) as the sidebar's "+ 新建账号".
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

            Text("新建第一个账号")
                .font(.system(size: 20, weight: .semibold))
                .tracking(-0.35)
                .foregroundStyle(Palette.ink)
                .padding(.bottom, 8)

            Text("每个账号都是一个独立的隔离环境。可以先用你的 Mac 的网络几秒建好，之后随时绑定固定节点（出口 IP 固定、零直连）。")
                .font(.system(size: 13))
                .foregroundStyle(Palette.ink2)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 24)

            Button { model.newAccount() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus").font(.system(size: 12.5, weight: .semibold))
                    Text("新建第一个账号")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(CCButtonStyle(kind: .primary, large: true))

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

struct NodeField: View {
    @Binding var text: String
    var placeholder: String
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5, design: .monospaced))
            .focused($isFocused)
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white)
                    .shadow(color: isFocused ? Palette.accent.opacity(0.18) : .clear, radius: 3)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isFocused ? Palette.accent : Palette.hairline2, lineWidth: isFocused ? 1 : 0.5)
            )
            .animation(.easeOut(duration: 0.12), value: isFocused)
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

import AppKit
import CCHCore
import SwiftUI

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        ZStack {
            if model.showsFirstUse {
                HStack(spacing: 0) {
                    FirstUseSidebar().frame(width: 244)
                    FirstUseView(wizard: model.firstWizard)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Palette.cardSurface)
                }
            } else {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    SidebarView().navigationSplitViewColumnWidth(min: 214, ideal: 230, max: 270)
                } detail: {
                    detailContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Palette.workspaceSurface)
                }
            }
        }
        .toolbar(removing: .sidebarToggle)
        .overlay(alignment: .top) { ToastView() }
        .sheet(item: $model.sheet) { sheet in
            Group {
                switch sheet {
                case .firstAccount: NodeSheet(wizard: model.firstWizard)
                case .accountEntry(let mode, let prefill): AccountEntrySheet(model: model, mode: mode, prefill: prefill)
                case .replaceNode(let rt): NodeSheet(wizard: NodeWizard(model: model, kind: .replace(rt), prefill: nil))
                case .exportBackup(let rt): ExportBackupSheet(rt: rt)
                case .preferences: PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache)
                case .baseSetup: BaseSetupView(setup: model.baseSetup, inSheet: true)
                case .guide: GuideSheet()
                }
            }
            .environment(\.locale, model.interfaceLocale)
        }
        .modifier(DialogsModifier())
        .environment(\.locale, model.interfaceLocale)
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
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
                   let logo = NSImage(contentsOf: url) {
                    Image(nsImage: logo).resizable().frame(width: 30, height: 30)
                }
                Text(verbatim: "cchouse").font(.system(size: 22, weight: .bold))
            }
            .padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 20)
            Text(model.words("我的环境", "My environments"))
                .font(.system(size: 11, weight: .medium)).foregroundStyle(Color(hex: 0xB2C6DE))
                .padding(.horizontal, 10)
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(model.runtimes) { rt in SidebarRow(rt: rt) }
                }
            }
            .frame(height: min(CGFloat(model.runtimes.count) * 64, 400))
            Button { model.newAccount() } label: {
                Label(model.words("新建环境", "New environment"), systemImage: "plus")
                    .font(.system(size: 13)).frame(maxWidth: .infinity).padding(.vertical, 11)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .disabled(!model.canCreateAccount).help(model.interfaceText(model.newAccountHelp))
            Spacer(minLength: 12)
            Text(model.words("本机 · 独立账号环境", "On this Mac · isolated environments"))
                .font(.system(size: 12)).foregroundStyle(Color(hex: 0xBBCCDF))
                .padding(.horizontal, 9)
            InterfaceLanguagePicker().menuStyle(.borderlessButton).fixedSize()
                .padding(.horizontal, 9).padding(.top, 3)
        }
        .padding(.horizontal, 15).padding(.bottom, 18)
        .foregroundStyle(.white).environment(\.colorScheme, .dark)
        .background {
            LinearGradient(colors: [Color(hex: 0x293F62), Color(hex: 0x122540)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
        }
    }
}

struct SidebarRow: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        let active = model.selectedID == rt.id
        Button { model.selectedID = rt.id } label: {
            HStack(spacing: 10) {
                Text(String(rt.config.displayName.prefix(1)))
                    .font(.system(size: 15, weight: .medium)).foregroundStyle(Color(hex: 0x634523))
                    .frame(width: 30, height: 30).background(Color(hex: 0xFAE4C1), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(rt.config.displayName).font(.system(size: 13.5, weight: active ? .semibold : .medium)).lineLimit(1)
                        if model.showsDefaultControls, model.isDefault(rt) { DefaultPill() }
                    }
                    HStack(spacing: 5) {
                        StatusDot(color: rt.workspaceStatusDot, size: 5)
                        Text(localizedStatus).font(.system(size: 10.5)).lineLimit(1)
                    }.foregroundStyle(Color(hex: 0xB8CBE1))
                }
                Spacer(minLength: 0)
            }
            .padding(10).foregroundStyle(.white)
            .background(.white.opacity(active ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(active ? 0.18 : 0)))
        }.buttonStyle(.plain)
        .accessibilityLabel(Self.accessibilityLabel(name: rt.config.displayName, status: localizedStatus))
        .accessibilityAddTraits(Self.accessibilityTraits(active: active))
        .accessibilityIdentifier(Self.accessibilityIdentifier(rt.id))
        .contextMenu {
            let powerRefusal = PowerControlSpec.disabledReason(vmState: rt.vmState, lifecycleRefusal: rt.lifecycleRefusal)
            Button(model.interfaceText(PowerControlSpec.title(rt.vmState))) { model.powerToggle(rt) }
                .disabled(powerRefusal != nil)
            if let powerRefusal { Text(model.interfaceText(powerRefusal)) }
            if model.showsDefaultControls, !model.isDefault(rt) { Button(model.interfaceText("设为默认")) { model.setDefault(rt) } }
        }
    }

    private var localizedStatus: String {
        if let startup = rt.startupStatusLabel {
            return model.words(startup, rt.awaitingGuestStartup ? "Starting…" : "Not responding")
        }
        if rt.showsDisconnect { return model.words(AccountPhase.pausedDisconnected.label, "Network paused") }
        let network: String
        switch rt.mode {
        case .hostDirect: network = model.words("本机网络", "Mac network")
        case .offline: network = model.words("离线", "Offline")
        case .fixedNode: network = rt.city
        }
        return rt.vmState == .stopped ? network + model.words(" · 已关机", " · Stopped") : network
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

/// Scheme A header, tabs and live content share the selected account and lifecycle gates.
struct WorkspaceView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceHeader(rt: rt)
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
                    Button(model.interfaceText(PowerControlSpec.title(.running))) { model.powerToggle(rt) }.buttonStyle(.cc)
                        .disabled(PowerControlSpec.disabledReason(vmState: rt.vmState, lifecycleRefusal: rt.lifecycleRefusal) != nil)
                }
            case .error(let err)?:
                errorBanner(err) {
                    Button(model.interfaceText("好")) { rt.lastError = nil }.buttonStyle(.cc)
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
        .background(Palette.workspaceSurface)
    }

    private func errorBanner<Action: View>(_ error: String, @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 12) {
            Text(model.interfaceText(error)).font(.system(size: 12.5)).foregroundStyle(Palette.dangerText)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            action()
        }
        .workspaceBanner(background: Palette.dangerBg, divider: Palette.dangerBorder)
    }
}

/// Visible workspace chrome, shared by the live app and snapshots.
struct WorkspaceHeader: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        let spec = WorkspaceScreenSpec.derive(vmState: rt.vmState, needsBinding: NodeWizard.needsBinding(rt),
                                             lifecycleRefusal: rt.lifecycleRefusal, startupStatus: rt.startupStatusLabel,
                                             awaitingGuestStartup: rt.awaitingGuestStartup, disconnected: rt.showsDisconnect)
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(model.words("账号环境", "Environment"))
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.ink3)
                    Text(rt.config.displayName).font(.system(size: 32, weight: .bold)).tracking(-0.8)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Text(model.words(spec.status, spec.englishStatus))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(spec.needsAttention ? Palette.amber : spec.isRunning ? Palette.greenText : Palette.ink2)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(spec.needsAttention ? Palette.amberSoft : spec.isRunning ? Palette.green.opacity(0.08) : Palette.controlSurface, in: Capsule())
                    .overlay(Capsule().strokeBorder(spec.needsAttention ? Palette.amber.opacity(0.25) : spec.isRunning ? Palette.greenText.opacity(0.2) : Palette.hairline2))
                    .accessibilityIdentifier("workspace.status")
                Button(model.words(spec.powerTitle, rt.vmState == .stopped ? "Start" : "Stop")) { model.powerToggle(rt) }
                    .buttonStyle(WorkspaceSecondaryButtonStyle())
                    .disabled(spec.powerDisabledReason != nil)
                    .help(spec.powerDisabledReason.map(model.interfaceText) ?? model.words(spec.powerTitle, rt.vmState == .stopped ? "Start" : "Stop"))
                    .accessibilityIdentifier("workspace.power")
                MoreMenu(rt: rt)
            }
            WorkspaceTabs(rt: rt)
        }
        .padding(.horizontal, 36).padding(.top, 28)
    }
}

struct WorkspaceTabs: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        HStack(spacing: 5) {
            ForEach(AppModel.Tab.allCases) { item in
                let active = AppModel.visibleTab(model.tab, lifecycleRefusal: rt.lifecycleRefusal) == item
                Button { model.setTab(item) } label: {
                    VStack(spacing: 10) {
                        Text(title(item))
                            .font(.system(size: 14, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? Palette.workspaceAccent : Palette.ink2)
                            .padding(.horizontal, 14)
                        Rectangle().fill(active ? Palette.workspaceAccent : .clear).frame(height: 2)
                    }.padding(.top, 5).fixedSize(horizontal: true, vertical: false).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(rt.lifecycleRefusal != nil)
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityIdentifier("workspace.tab." + item.rawValue)
            }
            Spacer(minLength: 0)
        }
        .background(alignment: .bottom) { Rectangle().fill(Palette.hairline2).frame(height: 1) }
    }
    private func title(_ item: AppModel.Tab) -> String {
        switch item {
        case .overview: return model.words("概览", "Overview")
        case .browser: return model.words("浏览器", "Browser")
        case .terminal: return model.words("终端", "Terminal")
        }
    }

}

/// The 5-row native Liquid Glass "…" menu matching `.dropdown.more-menu`.
struct MoreMenu: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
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
                    Text(model.interfaceText(text))
                case .separator:
                    Divider()
                case .item(let item):
                    Button(role: item.danger ? .destructive : nil) {
                        perform(item.action)
                    } label: {
                        Text(model.interfaceText(item.title))
                        if let subtitle = Self.menuSubtitle(for: item) {
                            Text(model.interfaceText(subtitle))
                        }
                    }
                    .disabled(!item.isEnabled)
                }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 15, weight: .bold))
                .frame(width: 35, height: 32)
                .background(Palette.cardSurface, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.hairline2))
        }
        .menuStyle(.borderlessButton).fixedSize()
        .menuIndicator(.hidden)
        .frame(width: 35, height: 32)
        .background(Palette.cardSurface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.hairline2))
        .accessibilityIdentifier("workspace.more")
        .help(model.interfaceText("更多"))
        .accessibilityLabel(model.interfaceText("更多"))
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
                    Text(model.interfaceText(text))
                        .font(.system(size: 12)).foregroundStyle(Palette.ink3)
                        .lineLimit(2)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                case .separator:
                    Rectangle().fill(Palette.hairline2).frame(height: 0.5).padding(.horizontal, 8).padding(.vertical, 4)
                case .item(let item):
                    MoreMenuRow(title: item.title, code: item.code, danger: item.danger) {
                        perform(item.action)
                    }
                    .disabled(!item.isEnabled)
                    .help(model.interfaceText(item.disabledReason ?? item.code ?? ""))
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
        case .delete: model.dialog = .delete(rt)
        }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        model.showToast("已复制 %@", arguments: [String(describing: (s.count > 28 ? String(s.prefix(28)) + "…" : s))])
    }
}

private struct MoreMenuRow: View {
    @EnvironmentObject private var model: AppModel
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
                Text(model.interfaceText(title))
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
            (Text(model.interfaceText(Self.title)).bold().foregroundColor(Palette.dangerStrong)
             + Text(rt.reconnecting ? model.interfaceFormat(" · 重试中（%@）", arguments: [String(max(rt.retryCount, 1))]) : ""))
                .help(model.interfaceText(rt.lastError ?? ""))
            Spacer()
            HStack(spacing: 7) {
                Button(model.interfaceText("更换")) { model.sheet = .replaceNode(rt) }.buttonStyle(.cc)
                Button(model.interfaceText("重试")) { rt.reconnectNow() }.buttonStyle(.ccPrimary)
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
            Text(model.interfaceText(model.tab == .browser ? "请在下方完成授权" : "等待浏览器授权…"))
            Spacer()
            if model.tab != .browser { Button(model.interfaceText("去授权")) { model.setTab(.browser) }.buttonStyle(CCLinkButtonStyle(tint: Palette.infoText)) }
            Button(model.interfaceText("取消")) { model.cancelOAuth() }.buttonStyle(.cc)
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
    @EnvironmentObject private var model: AppModel
    var text: String
    var body: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(model.interfaceText(text)).font(.system(size: 13)).foregroundStyle(Palette.ink2)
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
                Text(t.localizationKey.map { model.interfaceFormat($0, arguments: t.arguments) } ?? model.interfaceText(t.message))
                if let undo = t.undo {
                    Button(model.interfaceText("撤销")) { undo(); }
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
                Button(model.interfaceText(OnboardingSpec.restoreTitle)) {
                    model.restoreBackup()
                }
                .buttonStyle(.cc)
                .disabled(!model.canCreateAccount)
                .help(model.interfaceText(model.newAccountHelp))

                Spacer()

                Button {
                    model.newAccount()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus").font(.system(size: 11.5, weight: .semibold))
                        Text(model.interfaceText(OnboardingSpec.newAccountTitle))
                    }
                }
                .buttonStyle(.ccPrimary)
                .disabled(!model.canCreateAccount)
                .help(model.interfaceText(model.newAccountHelp))
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}

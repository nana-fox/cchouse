import AppKit
import CCHCore
import SwiftUI

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    // A follow-up panel must wait until the current sheet has actually closed.
    @State private var afterSheetDismiss: (() -> Void)?

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 168, ideal: 184, max: 250)
        } detail: {
            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.canvas.ignoresSafeArea(.container, edges: .top))
        }
        .overlay(alignment: .top) { ToastView() }
        .sheet(item: $model.sheet, onDismiss: {
            let action = afterSheetDismiss
            afterSheetDismiss = nil
            action?()
            model.runPendingAfterSheetDismiss()
        }) { sheet in
            switch sheet {
            case .accountEntry(let mode, let prefill):
                AccountEntrySheet(model: model, mode: mode, prefill: prefill, afterDismiss: $afterSheetDismiss)
            case .replaceNode(let rt): NodeSheet(wizard: NodeWizard(model: model, kind: .replace(rt), prefill: nil))
            case .renameAccount(let rt): RenameAccountSheet(rt: rt)
            case .exportBackup(let rt): ExportBackupSheet(rt: rt)
            case .preferences: PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache)
            case .baseSetup: BaseSetupView(setup: model.baseSetup, inSheet: true)
            case .guide: GuideSheet()
            case .hostConnect(let spec, let entry, let paths, let confirm):
                HostConnectConfirmationSheet(spec: spec, entry: entry, paths: paths, onCancel: { model.sheet = nil }) {
                    afterSheetDismiss = confirm
                    model.sheet = nil
                }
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
            WorkspaceView(rt: rt, sidebarExpanded: columnVisibility == .all).id(rt.id)
        } else if model.showsSetupPage {
            BaseSetupView(setup: model.baseSetup)
                .navigationTitle("cchouse")
                .navigationSubtitle("")
                .toolbar { emptyStateToolbar }
        } else {
            WelcomeView()
                .navigationTitle("cchouse")
                .navigationSubtitle("")
                .toolbar { emptyStateToolbar }
        }
    }

    @ToolbarContentBuilder
    private var emptyStateToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            EmptyStateMoreMenu()
        }
    }
}

struct SidebarView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if let rt = model.selected {
                WorkspaceSidebar(rt: rt).id(rt.id)
            } else {
                Spacer()
            }
            Button { model.presentGlobalSheet(.preferences) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "gearshape").font(.cc(.status)).frame(width: 18)
                    Text("设置").font(.cc(.workspaceName))
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(SidebarItemStyle(selected: false))
            .disabled(!model.canPresentGlobalSheet)
            .accessibilityIdentifier("sidebar.settings")
            .padding(.horizontal, 8).padding(.bottom, 21)
        }
        .padding(.leading, 4)
        .padding(.trailing, 2)
        .background {
            RoundedRectangle(cornerRadius: Radius.sidebar, style: .continuous)
                .fill(.regularMaterial)
                .hairlineBorder(RoundedRectangle(cornerRadius: Radius.sidebar, style: .continuous))
                .padding(.leading, 6).padding(.trailing, 2).padding(.vertical, 6)
                .background(Palette.canvas)
                .ignoresSafeArea()
        }
    }
}

private struct WorkspaceSidebar: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    @State private var knownServices: [PluginLibrary.Entry] = []
    private var services: [PluginLibrary.Entry]? { model.sidebarServices(for: rt) }
    @FocusState private var focused: SidebarDestination?
    /// The row that got the focus from a click: it shows no keyboard ring until the keyboard is used.
    @State private var clicked: SidebarDestination?

    private var current: SidebarDestination {
        if let id = model.serviceID { return .service(id) }
        return .tab(model.visibleTab)
    }

    private func select(_ target: SidebarDestination) {
        guard model.selected === rt, model.canPresentGlobalSheet else { return }
        switch target {
        case .tab(let tab):
            guard model.canSelectWorkspaceTab(tab) else { return }
            model.setTab(tab)
            if tab == .application, rt.desktopAppProjection.installed?.hasWindow != true,
               model.desktopRow(for: rt)?.spec.open == .current {
                model.requestDesktopOpen(rt)
            }
        case .service(let id): model.showService(id, in: rt)
        }
    }

    var body: some View {
        let installed = services
        let extensions = model.sidebarExtensions(for: rt, services: installed, lastKnown: knownServices)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                MoreMenu(rt: rt)
                WorkspacePowerSwitch(rt: rt)
            }
            .padding(.leading, 18).padding(.trailing, 14).padding(.vertical, 10)
            List {
                destination(.overview, "square.grid.2x2")
                destination(.browser, "safari")
                destination(.terminal, "terminal")
                if extensions.hasRows {
                    Section {
                        if extensions.desktop {
                            extensionRow(DesktopAppUX.shortName, item: .tab(.application), entry: nil)
                                .disabled(!model.canSelectWorkspaceTab(.application))
                        }
                        ForEach(extensions.services, id: \.id) { entry in
                            extensionRow(entry.name, item: .service(entry.id), entry: entry)
                                .disabled(installed == nil || rt.lifecycleRefusal != nil)
                        }
                        if extensions.needsCheck {
                            Button("检查扩展") { model.presentGlobalSheet(.extensions) }
                                .buttonStyle(.ccLinkQuiet).disabled(!model.canOpenExtensions)
                        }
                    } header: {
                        VStack(spacing: 9) {
                            Divider()
                            HStack {
                                Text("扩展").font(.cc(.footnote, weight: .semibold))
                                    .foregroundStyle(Palette.ink2)
                                Spacer()
                                Button { model.presentGlobalSheet(.extensions) } label: {
                                    Image(systemName: "slider.horizontal.3")
                                        .font(.cc(.status)).frame(width: 24, height: 24)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(ExtensionsEntrySpec.title)
                                .help(ExtensionsEntrySpec.title)
                                .disabled(!model.canOpenExtensions)
                            }
                        }
                        .padding(.leading, 4).padding(.trailing, 10).padding(.bottom, 4)
                    }
                }
            }
            .listStyle(.sidebar)
            .contentMargins(.horizontal, 0, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 34)
        }
        .onChange(of: installed, initial: true) { _, current in
            guard let current else { return }
            knownServices = current
        }
        .onChange(of: focusable) { _, items in
            guard let focused, !items.contains(focused) else { return }
            self.focused = items.contains(current) ? current : items.first
        }
        .onChange(of: focused) { _, item in
            if item != clicked { clicked = nil }
        }
    }

    /// The enabled rows in display order.
    private var focusable: [SidebarDestination] {
        let installed = services
        let extensions = model.sidebarExtensions(for: rt, services: installed, lastKnown: knownServices)
        var items = AppModel.Tab.standard.filter { model.canSelectWorkspaceTab($0) }.map(SidebarDestination.tab)
        if extensions.desktop && model.canSelectWorkspaceTab(.application) { items.append(.tab(.application)) }
        if installed != nil && rt.lifecycleRefusal == nil {
            items += extensions.services.map { .service($0.id) }
        }
        return items
    }

    /// Arrows only move the focus: entering a page may start the environment and hands it the keyboard.
    private func move(from item: SidebarDestination, forward: Bool) {
        clicked = nil
        guard let next = SidebarDestination.adjacent(to: item, in: focusable, forward: forward) else { return }
        focused = next
    }

    private func row<Icon: View>(_ item: SidebarDestination, _ title: String, @ViewBuilder icon: () -> Icon) -> some View {
        let selected = current == item
        return Button {
            clicked = item
            focused = item
            select(item)
        } label: {
            HStack(spacing: 10) {
                icon().frame(width: 18).accessibilityHidden(true)
                Text(title).font(.cc(.workspaceName, weight: selected ? .medium : .regular))
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(SidebarItemStyle(selected: selected, keyboardFocused: focused == item && clicked != item))
        .accessibilityAddTraits(selected ? .isSelected : [])
        // Arrow navigation must work even when macOS skips buttons in the Tab order.
        .focusable(interactions: .edit)
        .focusEffectDisabled()
        .focused($focused, equals: item)
        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
            guard key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return .ignored }
            move(from: item, forward: key.key == .downArrow)
            return .handled
        }
        .onKeyPress(keys: [.return, .space], phases: .down) { key in
            guard key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return .ignored }
            select(item)
            return .handled
        }
        .listRowInsets(EdgeInsets(top: 1, leading: -8, bottom: 1, trailing: -8))
    }

    private func extensionRow(_ name: String, item: SidebarDestination, entry: PluginLibrary.Entry?) -> some View {
        let icon = entry.flatMap { model.plugins.indexIcon(for: $0.id) }
        let desktopIcon = model.store.desktopCatalog.index?.apps.first { $0.id == DesktopAppRules.appID }?.icon
        return row(item, name) {
            PluginIconView(name: name, artifact: entry, paths: rt.paths, size: 20,
                           fallback: entry == nil ? .desktopApp : nil,
                           indexIcon: .init(category: entry == nil ? .app : .plugin,
                                            ref: entry == nil ? desktopIcon : icon))
        }
        .help(name)
        .contextMenu {
            Button("从侧栏隐藏") { model.setSidebarVisibility(false, for: item, in: rt) }
            Button(ExtensionsEntrySpec.title) { model.presentGlobalSheet(.extensions) }.disabled(!model.canOpenExtensions)
        }
    }
    private func destination(_ tab: AppModel.Tab, _ icon: String) -> some View {
        row(.tab(tab), tab.title) {
            Image(systemName: icon).font(.cc(.status, weight: current == .tab(tab) ? .medium : .regular))
        }
        .disabled(!model.canSelectWorkspaceTab(tab))
        .accessibilityIdentifier("sidebar." + tab.rawValue)
    }
}

private struct SidebarItemStyle: ButtonStyle {
    let selected: Bool
    var keyboardFocused = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let active = contrast == .increased ? 0.22 : (scheme == .dark ? 0.135 : 0.085)
        let highlight = selected ? active : (hovered && enabled ? 0.055 : 0)
        configuration.label
            .foregroundStyle(enabled ? Palette.ink : Palette.controlDisabledInk)
            .background(Palette.ink.opacity(configuration.isPressed ? active : highlight),
                        in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            // A ring, not a fill: the current page keeps the fill, so both stay readable on the same row.
            .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous),
                            keyboardFocused ? Palette.accent : .clear, width: 2)
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
    }
}

struct SidebarRow: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        let active = model.selectedID == rt.id
        HStack(spacing: 5) {
            Text(rt.config.displayName)
                .font(.cc(.workspaceName, weight: .semibold)).lineLimit(1)
            Image(systemName: "chevron.down").font(.cc(.inline, weight: .medium)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Group {
                if let flag = rt.workspaceExitFlag {
                    Text(flag)
                } else {
                    StatusDot(color: rt.workspaceStatusDot, size: 7, halo: false)
                }
            }
            .frame(width: 18)
        }
        .frame(height: 30)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(name: rt.config.displayName, status: rt.workspaceSidebarStatus))
        .accessibilityAddTraits(Self.accessibilityTraits(active: active))
        .accessibilityIdentifier(Self.accessibilityIdentifier(rt.id))
        .contextMenu {
            let powerRefusal = rt.powerControl.toggleRefusal
            let spec = model.moreMenuSpec(for: rt)
            let headerStatus = Self.headerStatus(in: spec)
            let entries = Self.contextMenuEntries(from: spec)
            Button {
                model.powerToggle(rt)
            } label: {
                Text(PowerControlSpec.title(rt.vmState))
                if let powerRefusal, powerRefusal != headerStatus {
                    Text(powerRefusal)
                }
            }
            .disabled(!Self.powerMenuEnabled(powerRefusal: powerRefusal, canPresentGlobalSheet: model.canPresentGlobalSheet))
            Divider()
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                switch entry {
                case .status(let text):
                    Text(text)
                case .separator:
                    Divider()
                case .item(let item):
                    Button(role: item.danger ? .destructive : nil) {
                        model.performMoreMenuAction(item.action, for: rt)
                    } label: {
                        Text(item.title)
                        if let subtitle = MoreMenu.menuSubtitle(for: item, headerStatus: headerStatus) {
                            Text(subtitle)
                        }
                    }
                    .disabled(!Self.contextMenuItemEnabled(item, canPresentGlobalSheet: model.canPresentGlobalSheet))
                }
            }
        }
    }

    static func headerStatus(in spec: MoreMenuSpec) -> String? {
        for entry in spec.entries {
            if case .status(let text) = entry { return text }
        }
        return nil
    }

    static func contextMenuEntries(from spec: MoreMenuSpec) -> [MoreMenuSpec.Entry] {
        let excluded: Set<MoreMenuSpec.Action> = [.extensions, .preferences]
        var result: [MoreMenuSpec.Entry] = []
        var pendingSeparator = false
        for entry in spec.entries {
            switch entry {
            case .status(let text):
                result.append(.status(text))
            case .separator:
                if result.contains(where: { if case .item = $0 { return true }; return false }) {
                    pendingSeparator = true
                }
            case .item(let item):
                guard !excluded.contains(item.action) else { continue }
                if pendingSeparator {
                    result.append(.separator)
                    pendingSeparator = false
                }
                result.append(.item(item))
            }
        }
        return result
    }

    static func powerMenuEnabled(powerRefusal: String?, canPresentGlobalSheet: Bool) -> Bool {
        canPresentGlobalSheet && powerRefusal == nil
    }

    static func contextMenuItemEnabled(_ item: MoreMenuSpec.Item, canPresentGlobalSheet: Bool) -> Bool {
        guard item.isEnabled else { return false }
        switch item.action {
        case .copyCommand, .setDefault:
            return true
        case .rename, .restart, .exportBackup, .reset, .delete, .extensions, .preferences:
            return canPresentGlobalSheet
        }
    }

    static func accessibilityLabel(name: String, status: String) -> String { "\(name)，\(status)" }
    static func accessibilityTraits(active: Bool) -> AccessibilityTraits { active ? [.isButton, .isSelected] : [.isButton] }
    static func accessibilityIdentifier(_ id: AccountID) -> String { "sidebar.account.\(id.rawValue)" }
}

extension AccountRuntime {
    func workspaceBootOverlay(for tab: AppModel.Tab) -> String? {
        // A timed-out stop is no longer in progress, even while its operation keeps the permit.
        if stopWedged { return nil }
        if tab != .overview, let bootText {
            // Shutting down mid-boot. A restart or network switch keeps its own label.
            return vmState == .stopping && (operation == nil || upgradeTask != nil) ? powerControl.progress : bootText
        }
        return isResetting ? "正在重置…" : nil
    }
}

/// The one banner a workspace shows, most urgent first.
enum WorkspaceBanner: Equatable {
    case disconnect
    case wakeVerifying
    case connecting
    case startupError(String)
    case error(String)
    case hostSpace(String)
    case browserOpened
    case baseSetup

    static func pick(disconnected: Bool, wakeVerifying: Bool = false, connecting: Bool = false,
                     error: String?, browserOpened: Bool,
                     startupError: String? = nil, baseNeedsSetup: Bool = false, hostSpace: String? = nil) -> WorkspaceBanner? {
        if let startupError { return .startupError(startupError) }
        if wakeVerifying { return .wakeVerifying }
        if connecting { return .connecting }
        if disconnected { return .disconnect }
        if let error { return .error(error) }
        if let hostSpace { return .hostSpace(hostSpace) }
        if browserOpened { return .browserOpened }
        return baseNeedsSetup ? .baseSetup : nil
    }

    @MainActor
    static func pick(for rt: AccountRuntime,
                     baseNeedsSetup: Bool = false, hostSpace: String? = nil) -> WorkspaceBanner? {
        pick(disconnected: rt.showsDisconnect,
             wakeVerifying: rt.showsWakeVerification,
             connecting: rt.showsConnectingBanner,
             error: rt.workspaceBannerError,
             browserOpened: rt.browserOpened,
             startupError: rt.guestStartupError,
             baseNeedsSetup: baseNeedsSetup, hostSpace: hostSpace)
    }
}

struct HostSpaceBanner: View {
    let message: String
    var body: some View {
        Text(message)
            .font(.cc(.footnote))
            .foregroundStyle(Palette.natText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .workspaceBanner(background: Palette.natBg, divider: Palette.natBorder)
    }
}

/// One banner and one workspace for the selected environment.
struct WorkspaceView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var sidebarExpanded = true

    // Keep the traffic lights clear when collapsed. Banners above the guest retain their own space.
    private var fullHeightGuest: Bool {
        sidebarExpanded && GuestDisplayHostCoordinator.isDisplayBranchActive(for: rt, tab: model.visibleTab)
    }

    /// The terminal's colors while they also paint the title bar.
    private var titleBarChrome: TerminalChrome? {
        guard model.visibleTab == .terminal, rt.vmState != .stopped else { return nil }
        return TerminalChrome(palette: model.terminalPalette(appearanceIsDark: colorScheme == .dark))
    }

    @ViewBuilder private var environmentEntry: some View {
        let entry = HStack(spacing: 8) {
            if #available(macOS 26, *) {
                // Its own capsule: the shared one would merge it with the terminal's directory menu.
                MoreMenu(rt: rt, inToolbar: true).buttonStyle(.glass).buttonBorderShape(.capsule)
            } else {
                MoreMenu(rt: rt, inToolbar: true)
            }
            WorkspacePowerSwitch(rt: rt)
        }
        // Otherwise the toolbar item reads the menu's label for the switch too.
        .accessibilityElement(children: .contain)
        if let titleBarChrome { entry.terminalToolbarControl(titleBarChrome) } else { entry }
    }

    var body: some View {
        VStack(spacing: 0) {
            // macOS 14 has no NSHostingController scene toolbar bridge: a row of its own, over no content.
            if #unavailable(macOS 15), !sidebarExpanded {
                environmentEntry.buttonStyle(.borderless)
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                    .padding(.horizontal, 18)
            }
            // At most one banner: 网关终态 > 启动未确认 > 唤醒核对 > 首连中 > 断开 > 错误 > 已打开网页 > 系统组件.
            if model.gatewayRestartRequired.contains(rt.id), rt.vmState == .running {
                DisconnectBanner(rt: rt, restartRequired: true)
            } else {
                switch WorkspaceBanner.pick(for: rt,
                                            baseNeedsSetup: model.baseNeedsSetup, hostSpace: model.hostDiskSpaceWarning) {
                case .wakeVerifying?:
                    WakeVerifyingBanner()
                case .connecting?:
                    ConnectingBanner(rt: rt)
                case .disconnect?:
                    DisconnectBanner(rt: rt)
                case .startupError(let err)?:
                    errorBanner(err) {
                        let refusal = rt.powerControl.restartRefusal
                        Button("重启") { model.restart(rt) }.buttonStyle(.cc)
                            .disabled(refusal != nil)
                            .help(refusal ?? "重启环境")
                    }
                case .error(let err)?:
                    errorBanner(err) {
                        Button("好") {
                            if rt.lastError == err { rt.lastError = nil }
                            else { rt.desktopGrantFailed = false }
                        }.buttonStyle(.cc)
                    }
                case .hostSpace(let message)?:
                    HostSpaceBanner(message: message)
                case .browserOpened?:
                    BrowserOpenedBanner(rt: rt)
                case .baseSetup?:
                    HStack(spacing: 12) {
                        Text(model.baseSetup.isWorking ? "正在准备系统组件…" : "系统组件未就绪，暂无法新建、恢复或重置环境。")
                            .font(.cc(.footnote))
                            .foregroundStyle(Palette.natText)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(model.baseSetup.isWorking ? "查看进度…" : "准备系统组件…") {
                            model.openBaseSetup()
                        }
                        .buttonStyle(.cc)
                        .disabled(!model.canPresentGlobalSheet)
                    }
                    .workspaceBanner(background: Palette.natBg, divider: Palette.natBorder)
                case nil:
                    EmptyView()
                }
            }
            ZStack {
                let visibleTab = model.visibleTab
                switch visibleTab {
                case .overview:
                    if let id = model.serviceID {
                        ScrollView {
                            ExtensionsCard(rt: rt, serviceID: id)
                                .frame(maxWidth: 680).padding(32).frame(maxWidth: .infinity)
                        }
                        .titleBarCover(!sidebarExpanded)
                        .id(id)
                    } else {
                        OverviewView(rt: rt, sidebarExpanded: sidebarExpanded)
                    }
                case .browser: BrowserView(rt: rt)
                case .terminal: TerminalTabView(rt: rt, sidebarExpanded: sidebarExpanded)
                case .application: DesktopAppWorkspace(rt: rt)
                }
                if let text = rt.workspaceBootOverlay(for: visibleTab) {
                    BootOverlay(text: text)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea(.container, edges: fullHeightGuest ? .top : [])
        }
        .background {
            // Keep the transparent title bar on the terminal palette even when a banner pushes the surface down.
            if let titleBarChrome {
                titleBarChrome.canvas
                    .ignoresSafeArea(.container, edges: .top)
            }
        }
        .toolbar {
            if !sidebarExpanded {
                if #available(macOS 26, *) {
                    ToolbarItem(placement: .navigation) { environmentEntry }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .navigation) { environmentEntry }
                }
            }
        }
        .navigationTitle(rt.config.displayName)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .task(id: model.capacityWarning(for: rt)) {
            if let warning = model.capacityWarning(for: rt) {
                await model.recheckDesktopCapacity(rt, warning: warning)
            }
        }
    }

    private func errorBanner<Action: View>(_ error: String, @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 12) {
            Text(error).font(.cc(.footnote)).foregroundStyle(Palette.dangerText)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            action()
        }
        .workspaceBanner(background: Palette.dangerBg, divider: Palette.dangerBorder)
    }
}

// Keep the read-only status and context menu on the trigger.
private struct WorkspaceButtonStyle: ButtonStyle {
    let rt: AccountRuntime

    func makeBody(configuration: Configuration) -> some View {
        SidebarRow(rt: rt)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

/// Powers the selected environment on or off. Only a confirmed VM state moves the switch.
struct WorkspacePowerSwitch: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        let power = rt.powerControl
        let hint = power.canCancelBrowser ? "关机" : power.transition ?? power.toggleRefusal ?? PowerControlSpec.title(rt.vmState)
        Button { model.powerSwitch(rt) } label: {
            Toggle("环境开关", isOn: .constant(power.isOn))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(Palette.green)
                .labelsHidden()
                .lightSwitchOutline(isOn: power.isOn)
                .allowsHitTesting(false)
                // A refused click still answers with the reason, so the switch only looks unavailable.
                .opacity(power.transition != nil ? 0 : (power.toggleRefusal == nil ? 1 : 0.5))
                .overlay { if power.transition != nil { ProgressView().controlSize(.small) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle("环境开关，" + rt.config.displayName, isOn: Binding(get: { power.isOn }, set: { _ in model.powerSwitch(rt) }))
                .accessibilityValue(power.accessibilityValue)
                .accessibilityHint(hint)
                .accessibilityIdentifier("environment.power")
        }
        .disabled(power.switchBusy || !model.canPresentGlobalSheet)
        .help(hint)
    }
}

private struct MenuAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct MoreMenu: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    /// The collapsed sidebar's stand-in in the title bar. `false`: the sidebar's own row.
    var inToolbar = false
    @State private var anchor = NSView()

    static let toolbarAnchorID = NSUserInterfaceItemIdentifier("toolbar.environment")

    var body: some View {
        Group {
            if inToolbar {
                Button(action: openMenu) { toolbarLabel }
                    .accessibilityIdentifier(Self.toolbarAnchorID.rawValue)
            } else {
                Button(rt.config.displayName, action: openMenu)
                    .buttonStyle(WorkspaceButtonStyle(rt: rt))
            }
        }
        .background(MenuAnchor(view: anchor))
        .onAppear { if inToolbar { anchor.identifier = Self.toolbarAnchorID } }
        .disabled(!model.canPresentGlobalSheet)
        .help("\(rt.config.displayName) · \(rt.workspaceSidebarStatus)" as String)
        .accessibilityLabel("环境菜单，\(rt.config.displayName)，\(rt.workspaceSidebarStatus)" as String)
    }

    private var toolbarLabel: some View {
        HStack(spacing: 6) {
            StatusDot(color: rt.workspaceStatusDot, size: 7)
            Text(rt.config.displayName)
                .font(.cc(.footnote, weight: .medium))
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 140, alignment: .leading)
            Image(systemName: "chevron.down").font(.cc(.inline, weight: .medium)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 5)
        .fixedSize()
    }

    private func openMenu() {
        Self.scheduleTracking {
            guard anchor.window != nil, model.canPresentGlobalSheet, model.selected === rt else { return }
            let controller = EnvironmentMenu(model: model, current: rt)
            // NSMenu keeps its delegate and targets weak during synchronous tracking.
            _ = withExtendedLifetime(controller) {
                controller.menu.popUp(positioning: nil, at: NSPoint(x: -8, y: anchor.bounds.minY), in: anchor)
            }
        }
    }

    static func scheduleTracking(_ block: @escaping @MainActor () -> Void) {
        // Return from AXPress first. Tracking inside a main-queue block would stall
        // main-queue and MainActor callbacks until the menu closes.
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated(block)
        }
    }

    static func menuSubtitle(for item: MoreMenuSpec.Item) -> String? {
        item.disabledReason
    }

    static func menuSubtitle(for item: MoreMenuSpec.Item, headerStatus: String?) -> String? {
        guard let reason = item.disabledReason, reason != headerStatus else { return nil }
        return reason
    }
}

/// Same banner across 概览 / 浏览器 / 终端.
struct DisconnectBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    var restartRequired = false

    var body: some View {
        HStack(spacing: 12) {
            if restartRequired {
                Text(Self.restartMessage)
                    .foregroundStyle(Palette.dangerStrong)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                let detail = Self.detailText(reconnecting: rt.reconnecting,
                                             retryCount: rt.retryCount,
                                             lastError: rt.networkError)
                (Text(Self.title).bold().foregroundStyle(Palette.dangerStrong)
                 + Text(detail).foregroundStyle(Palette.dangerText))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(rt.networkError ?? "")
            }
            Spacer(minLength: 0)
            if restartRequired {
                let refusal = rt.powerControl.restartRefusal
                Button("重启") { model.restart(rt) }.buttonStyle(.cc)
                    .fixedSize()
                    .disabled(refusal != nil)
                    .help(refusal ?? "重启环境")
            } else {
                HStack(spacing: 7) {
                    Button("更换") { model.sheet = .replaceNode(rt) }
                        .buttonStyle(.cc)
                        .fixedSize()
                        .gated(.network, by: rt.overview)
                    Button("重试") { rt.reconnectNow() }.buttonStyle(.ccPrimary).fixedSize()
                }
                .fixedSize()
            }
        }
        .font(.cc(.footnote))
        .foregroundStyle(Palette.dangerText)
        .workspaceBanner(background: Palette.dangerBg, divider: Palette.dangerBorder)
    }

    /// Concise single-line failure reason extracted from `lastError`, or `nil` when empty.
    /// Deduplicates redundant phrases already stated by the banner title.
    static func inlineReason(from lastError: String?) -> String? {
        guard let lastError else { return nil }
        let pausedMarker = "，" + AccountPhase.pausedDisconnected.label
        for line in lastError.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed == AccountRuntime.gatewayProbeFailure {
                return "代理连接超时或无响应"
            }
            if let range = trimmed.range(of: pausedMarker) {
                let prefix = trimmed[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                return prefix.isEmpty ? nil : prefix
            }
            return trimmed
        }
        return nil
    }

    /// Trailing status suffix appended after `title` (retrying count and/or concise failure reason).
    static func detailText(reconnecting: Bool, retryCount: Int, lastError: String?) -> String {
        var parts: [String] = []
        if reconnecting, retryCount > 0 {
            parts.append("重试中（\(retryCount)）")
        }
        if let reason = inlineReason(from: lastError) {
            parts.append(reason)
        }
        return parts.isEmpty ? "" : " · " + parts.joined(separator: " · ")
    }

    /// Same words as the sidebar and toolbar's 已暂停联网 (docs/ux/README.md §9).
    static let restartMessage = "网络异常，" + AccountPhase.pausedDisconnected.label + "，请先保存工作。"
    static let title = "网络已断开，" + AccountPhase.pausedDisconnected.label
}

/// Neutral workspace banner shown while verifying the exit IP across Mac sleep/wake.
struct WakeVerifyingBanner: View {
    static let message = "正在核对出口…"

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.mini)
            Text(Self.message)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .font(.cc(.footnote))
        .foregroundStyle(Palette.infoText)
        .workspaceBanner(background: Palette.infoBg, divider: Palette.infoBorder)
    }
}

/// Neutral workspace banner shown during initial connection after booting or hot-binding a fixed node.
struct ConnectingBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    static let message = "正在连接网络…"

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text(Self.message)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
            Button("更换") { model.sheet = .replaceNode(rt) }
                .buttonStyle(.cc)
                .fixedSize()
                .gated(.network, by: rt.overview)
        }
        .font(.cc(.footnote))
        .foregroundStyle(Palette.infoText)
        .workspaceBanner(background: Palette.infoBg, divider: Palette.infoBorder)
    }
}

struct BrowserOpenedBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        HStack(spacing: 8) {
            Text("已在此环境的浏览器中打开网页")
            Spacer()
            if model.visibleTab != .browser {
                Button("查看浏览器") { model.viewOpenedBrowser(rt) }.buttonStyle(.cc)
            }
            if model.visibleTab != .terminal {
                Button("返回终端") { model.returnToTerminal(from: rt) }.buttonStyle(.cc)
            }
            Button { model.dismissBrowserOpened(rt) } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(CCLinkButtonStyle(tint: Palette.infoText))
            .accessibilityLabel("关闭网页提示")
        }
        .font(.cc(.footnote))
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
            Text(text).font(.cc(.body)).foregroundStyle(Palette.ink2)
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
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if let undo = t.undo {
                    Button("撤销") { undo() }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 9).padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                        .fixedSize()
                }
            }
            .font(.cc(.footnote, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .frame(maxWidth: 460)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.toastSurface))
            .padding(.top, 12)
            .transition(.move(edge: .top).combined(with: .opacity))
            .onHover { hovering in
                model.setToastHovered(hovering)
            }
            .onAppear { Self.announce(t.message) }
            .onChange(of: t.id) { _, _ in Self.announce(t.message) }
            .id(t.id)
        }
    }

    static func announce(_ message: String) {
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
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

            if let disabledReason = model.welcomeDisabledReason {
                Text(disabledReason)
                    .font(.cc(.footnote))
                    .foregroundStyle(Palette.ink3)
                    .padding(.bottom, 10)
            }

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
                        Image(systemName: "plus").font(.cc(.control, weight: .semibold)).accessibilityHidden(true)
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

/// Trailing "…" utility menu shown on the 0-account Welcome and first-run Setup pages.
struct EmptyStateMoreMenu: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Menu {
            Button("设置…") { model.presentGlobalSheet(.preferences) }
                .disabled(!model.canPresentGlobalSheet)
            Button(ExtensionsEntrySpec.title) { model.presentGlobalSheet(.extensions) }
                .disabled(!model.canPresentGlobalSheet)
            Divider()
            Button("使用说明") { model.presentGlobalSheet(.guide) }
                .disabled(!model.canPresentGlobalSheet)
            Button("导出诊断包…") { model.exportDiagnostics() }
                .disabled(!model.canPresentGlobalSheet)
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuIndicator(.hidden)
        .help("更多")
        .accessibilityLabel("更多")
    }
}

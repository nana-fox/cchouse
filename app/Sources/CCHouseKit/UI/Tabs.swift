import AppKit
import CCHCore
import SwiftTerm
import SwiftUI

// MARK: 概览

struct OverviewView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    @State private var canvasWidth: CGFloat = 900
    var claudePreview: ClaudeCard.Preview?
    /// Snapshot tests pin the 扩展 card's rows.
    var extensionsPreview: ExtensionsCard.Preview?
    var sidebarExpanded = true

    /// From this canvas width the node and Claude cards sit side by side at equal height (2+1).
    static let twoColumnMinWidth: CGFloat = 760

    var body: some View {
        let twoColumn = canvasWidth >= Self.twoColumnMinWidth
        ScrollView {
            VStack(spacing: 16) {
                if model.baseAvailable, !model.claudeCache.isInstalled, !model.baseBlocksAccountActions {
                    ClaudeCodeBanner(cache: model.claudeCache)
                }
                if rt.restorePending {
                    NoteBox(tone: .amber, text: Self.restorePendingNote)
                }
                if twoColumn {
                    HStack(alignment: .top, spacing: 16) {
                        NodeCard(rt: rt, compact: true)
                        ClaudeCard(rt: rt, compact: true, preview: claudePreview)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    NodeCard(rt: rt, compact: false)
                    ClaudeCard(rt: rt, compact: false, preview: claudePreview)
                }
                FoldersCard(rt: rt)
                let application = model.desktopRowVisible(for: rt) ? model.desktopRow(for: rt) : nil
                if application != nil || ExtensionsCard.isShown(library: model.store.pluginLibrary, settings: rt.plugins.settings, preview: extensionsPreview) {
                    ExtensionsCard(rt: rt, preview: extensionsPreview, application: application)
                } else {
                    Button {
                        model.presentGlobalSheet(.extensions)
                    } label: {
                        Label("浏览扩展", systemImage: "puzzlepiece.extension")
                    }
                    .buttonStyle(.ccLink)
                    .disabled(!model.canOpenExtensions)
                    .accessibilityIdentifier("overview.browseExtensions")
                    .padding(.horizontal, 17)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: twoColumn ? 1036 : 700)
            .padding(.horizontal, twoColumn ? 30 : 20).padding(.vertical, 31)
            .frame(maxWidth: .infinity)
        }
        .ignoresSafeArea(.container, edges: sidebarExpanded ? .top : [])
        .titleBarCover(!sidebarExpanded)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { canvasWidth = $0 }
        .background(Palette.canvas)
        .onAppear { rt.refreshClaudeStatus() }
    }

    static let restorePendingNote = "备份恢复未完成，登录状态可能不完整。需要重新恢复时，从环境菜单删除后再恢复。"
}

extension AccountRuntime {
    /// 概览's control gate, from the same refusal the backend answers with.
    var overview: OverviewSpec {
        .derive(lifecycleRefusal: lifecycleRefusal, checking: checking,
                loginStartRefusal: vmState == .running ? nil : powerControl.startRefusal)
    }
}

extension View {
    /// The window controls sit over the page when the sidebar is collapsed, and a scroll view still draws under the title bar.
    func titleBarCover(_ covered: Bool) -> some View {
        overlay(alignment: .top) {
            if covered { Color.clear.frame(height: 0).background(Palette.canvas, ignoresSafeAreaEdges: .top) }
        }
    }

    /// A 概览 control: while the account refuses changes it is disabled and its help says why.
    func gated(_ control: OverviewSpec.Control, by spec: OverviewSpec, help: String = "") -> some View {
        disabled(!spec.isEnabled(control)).help(spec.disabledReason(control) ?? help)
    }
}

/// 概览 top banner while the shared Claude Code is missing: one click downloads it over the Mac's network.
struct ClaudeCodeBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var cache: ClaudeCache

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.cc(.control, weight: .semibold)).foregroundStyle(failed ? Palette.dangerText : Palette.accent)
            VStack(alignment: .leading, spacing: 6) {
                Text(text).font(.cc(.footnote)).foregroundStyle(failed ? Palette.dangerText : Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(failedDetail ?? "")
                if case .working(_, _, let fraction?) = cache.state { WizardProgressBar(value: fraction) }
            }
            Spacer(minLength: 8)
            if cache.isWorking {
                Button("取消") { model.cancelClaudeCode() }.buttonStyle(.cc)
            } else {
                Button(failed ? "重试" : "下载") { model.downloadClaudeCode() }.buttonStyle(.ccPrimary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: Radius.field, style: .continuous).fill(failed ? Palette.dangerBg : Palette.infoBg))
        .hairlineBorder(RoundedRectangle(cornerRadius: Radius.field, style: .continuous), failed ? Palette.dangerBorder : Palette.infoBorder)
    }

    private var failed: Bool { if case .failed = cache.state { return true }; return false }
    private var icon: String { cache.isWorking ? "arrow.down.circle" : (failed ? "exclamationmark.triangle" : "terminal") }

    private var text: String {
        switch cache.state {
        case .working(let title, let detail, _): return detail.map { "\(title) · \($0)" } ?? title
        case .failed: return "下载失败"
        case .idle: return "Claude Code 未下载"
        }
    }

    private var failedDetail: String? { if case .failed(let msg, _) = cache.state { return msg }; return nil }
}


struct Card<Content: View, Actions: View>: View {
    var label: String
    var fillHeight: Bool = false
    var shortSummary: Bool = false
    @ViewBuilder var actions: Actions
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(label)
                    .font(.cc(.emphasis, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                Spacer()
                actions
            }
            .frame(minHeight: 26)
            .padding(.bottom, fillHeight ? 12 : 4)
            content
            if fillHeight {
                Spacer(minLength: 0).layoutPriority(-1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: fillHeight ? (shortSummary ? 96 : 153) : nil, maxHeight: fillHeight ? .infinity : nil, alignment: .topLeading)
        .padding(.horizontal, 22).padding(.vertical, fillHeight ? 20 : 14)
        .background(
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .fill(Palette.cardSurface)
        )
        .hairlineBorder(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
    }
}

struct ClaudeCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    var compact: Bool = false
    /// Snapshot tests render a running account's card without booting a VM.
    var preview: Preview?
    @State private var showingUsage = false

    struct Preview {
        var vmState: AccountRuntime.VMState
        var status: ClaudeStatus?
    }

    var body: some View {
        let s = preview?.status ?? rt.claude
        let spec = ClaudeCardSpec.derive(status: s, vmState: preview?.vmState ?? rt.vmState, mode: rt.mode,
                                         needsBinding: NodeWizard.needsBinding(rt), loadError: rt.claudeStatusError)
        Card(label: spec.label, fillHeight: compact, shortSummary: rt.mode != .fixedNode) {
            if let header = spec.header {
                Text(header).font(.cc(.caption)).foregroundStyle(Palette.ink3).lineLimit(1)
            }
        } content: {
            switch spec.body {
            case .account:
                if let s {
                    HStack(alignment: .center, spacing: 8) {
                        Text(s.email ?? "已登录")
                            .font(.cc(.accountName, weight: .semibold))
                            .tracking(-0.2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let plan = s.plan {
                            PlanBadge(plan: plan)
                        }
                        Spacer(minLength: 0)
                    }
                    .help(Fmt.relative(s.fetchedAt) + "更新")
                    if s.email != nil {
                        HStack(spacing: 6) {
                            StatusDot(color: Palette.green, size: 6)
                            Text("已登录").font(.cc(.body))
                        }
                        .foregroundStyle(Palette.ink2)
                        .padding(.top, 9)
                    }
                    if spec.missingIdentity {
                        Text(ClaudeCardSpec.missingFields)
                            .font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if spec.showsUsage {
                        Spacer(minLength: 26)
                        Divider().padding(.bottom, 10)
                        Button { showingUsage = true } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "clock.arrow.circlepath")
                                Text(ClaudeCardSpec.usageTitle)
                                Spacer()
                                Image(systemName: "chevron.right").font(.cc(.inline, weight: .semibold))
                            }
                            .frame(minHeight: 25)
                            .contentShape(Rectangle())
                        }
                            .buttonStyle(.ccLinkQuiet)
                            .help(ClaudeCardSpec.cacheWarning)
                            .accessibilityHint(ClaudeCardSpec.cacheWarning)
                            .popover(isPresented: $showingUsage) {
                                CurrentUsage(rt: rt, model: model)
                            }
                            .onDisappear { showingUsage = false }
                            .onChange(of: model.selectedID) { _, _ in showingUsage = false }
                            .onChange(of: ObjectIdentifier(rt)) { _, _ in showingUsage = false }
                    }
                }
            case .browserSession:
                // Display only: Claude Code stays logged out, so nothing here prompts an authorization.
                HStack(alignment: .center, spacing: 8) {
                    Text(spec.text)
                        .font(.cc(.title, weight: .semibold)).tracking(-0.2)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let plan = spec.badge {
                        // The capsule keeps its width; a long email is the one that truncates.
                        PlanBadge(plan: plan).layoutPriority(1)
                    }
                    Spacer(minLength: 0)
                }
                Text("Claude Code 未登录").font(.cc(.footnote)).foregroundStyle(Palette.ink2)
            case .note(let text):
                // 离线 / 待绑定节点 is said once, on the 网络 card below; this card only says what unlocks a login.
                let note = Text(text).font(.cc(.emphasis)).foregroundStyle(Palette.ink2)
                let login = Button(spec.loginActionTitle ?? ClaudeCardSpec.loginTitle) { model.loginInTerminal(rt) }.buttonStyle(.ccPrimary)
                    .gated(.login, by: rt.overview)
                if compact, spec.login {
                    VStack(alignment: .leading, spacing: 4) {
                        note
                        Spacer(minLength: 0)
                        login.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    // Give this spacer the card's extra height before the spacer after its content.
                    .layoutPriority(1)
                } else {
                    HStack {
                        note
                        Spacer()
                        if spec.login { login }
                    }
                }
            }
        }
    }
}

/// The popover can outlive its anchor during transitions. Never hold its old snapshot.
private struct CurrentUsage: View {
    @ObservedObject var rt: AccountRuntime
    @ObservedObject var model: AppModel

    var body: some View {
        if model.selected === rt, rt.vmState == .running, rt.mode != .offline,
           let current = rt.claude, current.loggedIn, !current.usageCache.isEmpty {
            CachedUsage(status: current)
        } else {
            Text("暂无有效缓存").padding()
        }
    }
}

/// Read the time again while open, including after sleep. These are environment
/// records, not an account's current quota.
struct CachedUsage: View {
    let status: ClaudeStatus

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let windows = status.visibleUsage(at: context.date)
            VStack(alignment: .leading, spacing: 12) {
                Text(ClaudeCardSpec.cacheWarning).font(.cc(.emphasis))
                if windows.isEmpty {
                    Text("暂无有效缓存").font(.cc(.footnote))
                }
                ForEach(windows, id: \.period.rawValue) { window in
                    QuotaBar(name: window.period == .fiveHour ? "缓存 · 5 小时" : "缓存 · 7 天",
                             pct: window.percent, reset: String(window.reset.timeIntervalSince1970))
                }
            }
            .padding(16).frame(width: 330)
        }
    }
}

/// The plan capsule shared by Claude Code and browser accounts.
struct PlanBadge: View {
    var plan: String

    var body: some View {
        Text(plan).font(.cc(.caption, weight: .semibold)).foregroundStyle(Palette.ink2)
            .padding(.horizontal, 8).frame(height: 20)
            .background(Capsule().fill(Palette.planBadge))
            .fixedSize()
            .layoutPriority(1)
    }
}

struct QuotaBar: View {
    var name: String
    var pct: Double?
    var reset: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(name).foregroundStyle(Palette.ink2).font(.cc(.footnote, weight: .medium))
                Text(pct.map { "\(Int($0.rounded()))%" } ?? "—")
                    .font(.cc(.numeral(.s), weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Palette.ink)
                Spacer(minLength: 8)
                Text(Fmt.resetLabel(reset) ?? "").font(.cc(.caption)).foregroundStyle(Palette.ink3).lineLimit(1)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.hairline)
                    Capsule().fill(color)
                        .frame(width: g.size.width * CGFloat(min(max((pct ?? 0) / 100, 0), 1)))
                        .animation(.easeOut(duration: 0.3), value: pct)
                }
            }
            .frame(height: 4)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(name: name, pct: pct, reset: reset))
    }

    static func accessibilityLabel(name: String, pct: Double?, reset: String?) -> String {
        var parts = [name]
        if let pct {
            parts.append("已用 \(Int(pct.rounded()))%")
        } else {
            parts.append("暂无数据")
        }
        if let label = Fmt.resetLabel(reset), !label.isEmpty {
            parts.append(label)
        }
        return parts.joined(separator: "，")
    }

    private var color: SwiftUI.Color {
        switch Fmt.bar(pct ?? 0) {
        case .full: return Palette.red
        case .warn: return Palette.warn
        case .normal: return Palette.accent
        }
    }
}

struct NodeCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    var compact: Bool = false
    var previewBinding = false

    var body: some View {
        if rt.isBindingFixedNode || previewBinding {
            Card(label: "网络", fillHeight: compact) {
                ProgressView().controlSize(.small)
            } content: {
                Text(AccountRuntime.fixedNodeBindingStatus).font(.cc(.display, weight: .semibold))
            }
        } else {
            switch rt.mode {
            case .offline: offlineCard
            case .hostDirect: hostDirectCard
            case .fixedNode: fixedCard
            }
        }
    }

    @ViewBuilder private var networkButton: some View {
        let action = OverviewSpec.networkAction(mode: rt.mode, needsBinding: NodeWizard.needsBinding(rt))
        let button = Button(action.title) { model.sheet = .replaceNode(rt) }
        Group {
            if action.primary { button.buttonStyle(.ccPrimary) } else { button.buttonStyle(.cc) }
        }
        .gated(.network, by: rt.overview)
    }

    /// Offline: the state in large type and one button.
    private var offlineCard: some View {
        shortCard("离线", color: Palette.ink)
    }

    /// 本机网络 (VZNAT): a neutral state, with 绑定节点 one click away.
    private var hostDirectCard: some View {
        shortCard("本机网络", color: rt.phase == .stopped ? Palette.ink3 : Palette.ink)
    }

    private func shortCard(_ title: String, color: SwiftUI.Color) -> some View {
        let state = Text(title)
            .font(.cc(.display, weight: .semibold)).tracking(-0.27)
            .foregroundStyle(color)
        return Card(label: "网络", fillHeight: compact, shortSummary: true) {
            if !compact { networkButton }
        } content: {
            if compact {
                VStack(alignment: .leading, spacing: 4) {
                    state
                    Spacer(minLength: 0)
                    networkButton.frame(maxWidth: .infinity, alignment: .trailing)
                }
                .layoutPriority(1)
            } else {
                state
            }
        }
    }

    struct FixedCardDisplay: Equatable {
        let primaryText: String
        let usesStatusStyle: Bool
        let showsLastChecked: Bool
        let showsLatency: Bool
    }

    static func fixedCardDisplay(pendingBinding: Bool,
                                 networkDisplay: AccountRuntime.FixedNetworkDisplayState,
                                 probe: AccountConfig.Probe?) -> FixedCardDisplay {
        if pendingBinding {
            return .init(primaryText: "待绑定网络", usesStatusStyle: true,
                         showsLastChecked: false, showsLatency: false)
        }
        switch networkDisplay {
        case .none:
            return .init(primaryText: probe?.ip ?? "—", usesStatusStyle: false,
                         showsLastChecked: true, showsLatency: probe != nil)
        case .wakeVerifying:
            return .init(primaryText: WakeVerifyingBanner.message, usesStatusStyle: true,
                         showsLastChecked: false, showsLatency: false)
        case .connecting:
            return .init(primaryText: "正在连接…", usesStatusStyle: true,
                         showsLastChecked: false, showsLatency: false)
        case .disconnected:
            return .init(primaryText: AccountPhase.pausedDisconnected.label, usesStatusStyle: true,
                         showsLastChecked: false, showsLatency: false)
        }
    }

    static let highLatencyMessage = "延迟较高，使用中可能卡顿或断线"

    static func highLatencyNote(mode: NetworkMode, probe: AccountConfig.Probe?,
                                pendingBinding: Bool, showsDisconnect: Bool) -> String? {
        guard mode == .fixedNode, !pendingBinding, !showsDisconnect,
              let probe, probe.latencyMs >= NodeSheetSpec.highLatencyThresholdMs else {
            return nil
        }
        return highLatencyMessage
    }

    static func highLatencyNote(mode: NetworkMode, probe: AccountConfig.Probe?,
                                pendingBinding: Bool,
                                networkDisplay: AccountRuntime.FixedNetworkDisplayState) -> String? {
        highLatencyNote(mode: mode, probe: probe, pendingBinding: pendingBinding,
                        showsDisconnect: networkDisplay.blocksGuestSurface)
    }

    private func highLatencyInlineNote(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "exclamationmark.triangle")
                .font(.cc(.inline, weight: .medium))
            Text(text)
                .font(.cc(.caption))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Palette.amber)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func flaggedExitBadgeTitle(for record: FlaggedExitRecord) -> String {
        "已标记：\(record.reason.shortLabel)"
    }

    private func flaggedExitBadge(_ record: FlaggedExitRecord) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "flag.fill")
                .font(.cc(.micro, weight: .semibold))
            Text(Self.flaggedExitBadgeTitle(for: record))
                .font(.cc(.caption, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(Palette.dangerText)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Palette.dangerBg))
        .hairlineBorder(Capsule(), Palette.dangerBorder)
        .help(ExitRiskAdvisor.flaggedIPAdvisory(record)?.message ?? "")
    }

    private var fixedCard: some View {
        let probe = rt.displayedProbe
        let pending = NodeWizard.needsBinding(rt)
        let networkDisplay = rt.fixedNetworkDisplayState
        let display = Self.fixedCardDisplay(pendingBinding: pending,
                                            networkDisplay: networkDisplay,
                                            probe: probe)
        let flagged = pending ? nil : model.flaggedExitRecord(for: probe?.ip)
        let flaggableIP = pending ? nil : probe.flatMap { FlaggedExitStore.normalizeIP($0.ip) }
        let highLatency = Self.highLatencyNote(mode: rt.mode, probe: probe,
                                               pendingBinding: pending, networkDisplay: networkDisplay)
        return Card(label: "网络", fillHeight: compact) {
            HStack(spacing: 8) {
                if pending {
                    networkButton
                } else {
                    if rt.phase == .online { NodeProbeButton(rt: rt) }
                    NetworkSettingsMenu(ip: flaggableIP, flagged: flagged, rt: rt,
                                        checked: display.showsLastChecked ? probe.map { "上次检测  \(Fmt.relative($0.checkedAt))" } ?? "未检测" : nil)
                }
            }
        } content: {
            let endpointTooltip = pending ? nil : rt.config.proxy?.endpointLabel
            let detailTooltip = [endpointTooltip, display.showsLatency ? probe.map { "\($0.latencyMs)ms" } : nil]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            let latencyColor = highLatency != nil && rt.phase != .stopped
                ? Palette.amber
                : (rt.phase == .stopped ? Palette.ink3 : Palette.ink)
            if compact {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(display.primaryText)
                            .font(.cc(display.usesStatusStyle ? .display : .numeral(.l),
                                      weight: .semibold))
                            .monospacedDigit()
                            .tracking(display.usesStatusStyle ? -0.27 : 0)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(pending || rt.phase == .stopped ? Palette.ink3 : Palette.ink)
                        HStack(spacing: 6) {
                            if !pending, let flag = rt.workspaceExitFlag { Text(flag).accessibilityHidden(true) }
                            Text(pending ? "绑定后即可启动" : [rt.city, probe?.isp, rt.isTwoHop ? "经中转" : nil]
                                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                                .lineLimit(1)
                        }
                        .font(.cc(.body)).foregroundStyle(Palette.ink2)
                        if let flagged {
                            flaggedExitBadge(flagged)
                        }
                    }
                    if display.showsLatency, let probe {
                        Spacer(minLength: 14)
                        Rectangle().fill(Palette.hairline).frame(height: 0.5).padding(.bottom, 12)
                        HStack(alignment: .center) {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("延迟").font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                                Text("\(probe.latencyMs)")
                                    .font(.cc(.numeral(.s), weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(latencyColor)
                                Text("ms").font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                            }
                            Spacer(minLength: 8)
                            if rt.isTwoHop {
                                RouteHopsIndicator(twoHop: true, active: rt.phase == .online)
                            }
                        }
                        if let highLatency {
                            highLatencyInlineNote(highLatency)
                                .padding(.top, 8)
                        }
                    }
                }
                .help(detailTooltip)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 24) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(display.primaryText)
                                .font(.cc(display.usesStatusStyle ? .display : .numeral(.xl),
                                          weight: display.usesStatusStyle ? .semibold : .medium,
                                          design: display.usesStatusStyle ? .default : .monospaced))
                                .monospacedDigit()
                                .tracking(display.usesStatusStyle ? -0.27 : 0)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .foregroundStyle(pending || rt.phase == .stopped ? Palette.ink3 : Palette.ink)
                            Text(pending ? "绑定后即可启动" : [rt.city, probe?.isp, rt.isTwoHop ? "经中转" : nil]
                                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                            if let flagged {
                                flaggedExitBadge(flagged)
                            }
                        }
                        Spacer(minLength: 16)
                        if display.showsLatency, let probe {
                            VStack(alignment: .trailing, spacing: 8) {
                                HStack(alignment: .firstTextBaseline, spacing: 3) {
                                    Text("\(probe.latencyMs)")
                                        .font(.cc(.numeral(.m), weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(latencyColor)
                                    Text("ms")
                                        .font(.cc(.footnote))
                                        .foregroundStyle(Palette.ink2)
                                }
                                if rt.isTwoHop {
                                    RouteHopsIndicator(twoHop: true, active: rt.phase == .online)
                                }
                            }
                        }
                    }
                    if let highLatency {
                        highLatencyInlineNote(highLatency)
                            .padding(.top, 10)
                    }
                }
                .help(detailTooltip)
            }
        }
    }
}

private struct RouteHopsIndicator: View {
    var twoHop: Bool
    var active: Bool

    private var stops: [String] { twoHop ? ["本机", "中转", "出口"] : ["本机", "出口"] }

    var body: some View {
        HStack(spacing: 10) {
            ForEach(Array(stops.enumerated()), id: \.offset) { idx, label in
                VStack(spacing: 3) {
                    Circle()
                        .fill(active ? (idx == stops.count - 1 ? Palette.green : Palette.ink2) : Palette.grayDot)
                        .frame(width: 6, height: 6)
                    Text(label).font(.cc(.caption)).foregroundStyle(Palette.ink2)
                }
            }
        }
        .fixedSize()
        .background(alignment: .top) {
            Rectangle().fill(Palette.hairline2)
                .frame(height: 1).padding(.top, 2.5)
                .padding(.horizontal, CCType.caption.size)
        }
    }
}

/// Compact menu entry on the 网络 card for flagging/clearing exit IP risk.
private struct NetworkSettingsMenu: View {
    @EnvironmentObject var model: AppModel
    let ip: String?
    let flagged: FlaggedExitRecord?
    let rt: AccountRuntime
    let checked: String?

    var body: some View {
        Menu {
            if let checked { Text(checked) }
            Button(OverviewSpec.networkAction(mode: rt.mode, needsBinding: false).title) {
                guard model.selected === rt, rt.overview.isEnabled(.network) else { return }
                model.presentGlobalSheet(.replaceNode(rt))
            }
            .disabled(!rt.overview.isEnabled(.network))
            if let ip {
                Divider()
                Text(ip)
                Button(FlaggedExitReason.kyc.menuTitle) {
                    guard model.selected === rt else { return }
                    model.requestFlagExitIP(ip, reason: .kyc, from: rt)
                }
                Button(FlaggedExitReason.banned.menuTitle) {
                    guard model.selected === rt else { return }
                    model.requestFlagExitIP(ip, reason: .banned, from: rt)
                }
                if flagged != nil {
                    Button("清除风险标记") {
                        guard model.selected === rt else { return }
                        model.unflagExitIP(ip)
                    }
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.cc(.emphasis)).frame(width: 26, height: 26)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!model.canPresentGlobalSheet)
        .help(rt.overview.disabledReason(.network) ?? "网络设置")
        .accessibilityLabel("网络设置")
    }
}

private extension FlaggedExitReason {
    var menuTitle: String {
        switch self {
        case .kyc: return "标记为已触发验证（KYC）"
        case .banned: return "标记为已封禁"
        }
    }
}

/// Fixed-node health checks can update diagnostics or pause the connection.
struct NodeProbeButton: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    @MainActor
    static func runRecheck(for rt: AccountRuntime, model: AppModel) {
        guard rt.vmState == .running else {
            model.dialog = .error("请先启动环境，再检测网络。")
            return
        }
        guard rt.netConnected else {
            model.dialog = .error("网络尚未连接，请恢复联网后再检测。")
            return
        }
        rt.recheck { error in
            if let error { model.dialog = .error(error) }
            else { model.showToast("检测正常") }
        }
    }

    var body: some View {
        Button(rt.checking ? "检测中…" : "检测") {
            Self.runRecheck(for: rt, model: model)
        }
        .buttonStyle(.ccLink)
        .gated(.probe, by: rt.overview)
    }
}

struct FoldersCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        Card(label: "文件夹访问") {
            HStack(spacing: 14) {
                Toggle(isOn: Binding(get: { rt.config.samePath }, set: { model.setSamePath($0, for: rt) })) {
                    Text("沿用 Mac 路径").font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                }
                .toggleStyle(.checkbox).controlSize(.small)
                .gated(.samePath, by: rt.overview, help: "在环境内使用与 Mac 相同的绝对路径（支持 Git worktree）")
                Button { model.pickFolder(for: rt) } label: { Label("添加文件夹", systemImage: "plus") }
                    .buttonStyle(.ccLink)
                    .gated(.addFolder, by: rt.overview)
            }
        } content: {
            if rt.config.sharedFolders.isEmpty {
                let text = rt.restoredFolderNames.isEmpty
                    ? "暂无文件夹"
                    : "暂无文件夹（原备份含：\(rt.restoredFolderNames.joined(separator: "、"))）"
                Text(text)
                    .font(.cc(.body))
                    .foregroundStyle(Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 2)
            } else {
                Text(rt.vmState == .stopped ? "启动后可读写以下 Mac 文件夹" : "当前环境可读写以下 Mac 文件夹")
                    .font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                    .padding(.bottom, 3)
                VStack(spacing: 0) {
                    ForEach(Array(rt.config.sharedFolders.enumerated()), id: \.element.id) { idx, f in
                        if idx > 0 {
                            Rectangle().fill(Palette.hairline).frame(height: 0.5).padding(.horizontal, 10)
                        }
                        FolderRow(folder: f, rt: rt)
                    }
                }
                .padding(.horizontal, -10)
            }
        }
    }
}

/// Keep the Mac and guest paths distinguishable when the share uses an alias.
struct FolderRow: View {
    @EnvironmentObject var model: AppModel
    var folder: AccountConfig.SharedFolder
    @ObservedObject var rt: AccountRuntime
    @State private var hover = false
    @State private var copyHover = false
    @State private var directoryCommand: String?
    @Environment(\.colorScheme) private var colorScheme

    struct UnavailableBadge: Equatable {
        let label: String
        let detail: String?
        let isError: Bool
    }

    static func guestDisplayPath(rawGuestPath: String, samePath: Bool, isPreviewSamePath: Bool = false) -> String {
        if samePath && !isPreviewSamePath {
            return FolderPolicy.normalize(rawGuestPath)
        }
        return FolderPolicy.guestDisplay(rawGuestPath)
    }

    static func unavailableBadge(for state: AccountRuntime.FolderUnavailable?) -> UnavailableBadge? {
        guard let state else { return nil }
        switch state {
        case .missing:
            return .init(label: state.label, detail: state.detail, isError: false)
        case .needsReauthorization(let issue):
            return .init(label: state.label, detail: issue, isError: true)
        case .samePathPending(let issue):
            return .init(label: state.label, detail: issue ?? "同路径尚未就绪", isError: false)
        case .notMounted:
            return .init(label: state.label, detail: state.detail, isError: false)
        }
    }

    private var isPreviewSamePath: Bool {
        #if DEBUG
        return model.previewGuestSamePath(folder) != nil
        #else
        return false
        #endif
    }

    private var guestPath: String {
        Self.guestDisplayPath(rawGuestPath: model.projectGuestPath(folder, in: rt),
                              samePath: rt.config.samePath,
                              isPreviewSamePath: isPreviewSamePath)
    }

    private var hostDisplayPath: String {
        #if DEBUG
        if let path = model.previewGuestSamePath(folder) {
            return "~" + path.dropFirst("/Users/example".count)
        }
        #endif
        return FolderPolicy.display(folder.hostPath)
    }

    var body: some View {
        let unavailable = rt.folderUnavailable(folder)
        let badge = Self.unavailableBadge(for: unavailable)
        let name = (folder.hostPath as NSString).lastPathComponent
        let terminalHelp = unavailable?.detail ?? unavailable?.label ?? rt.lifecycleRefusal
            ?? (NodeWizard.needsBinding(rt) ? "需先绑定网络" : nil)
            ?? (rt.vmState == .stopped ? rt.powerControl.startRefusal : nil)
            ?? (rt.vmState == .stopping ? "正在关机" : "在当前环境的终端打开")
        HStack(spacing: 10) {
            FolderIcon(size: 26).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .font(.cc(.emphasis, weight: .medium)).foregroundStyle(Palette.ink)
                    .lineLimit(1).truncationMode(.middle)
                Text(rt.config.samePath ? guestPath : hostDisplayPath)
                    .lineLimit(1).truncationMode(.middle).help(folder.hostPath)
                if !rt.config.samePath {
                    Text("终端路径  \(guestPath)").lineLimit(1).truncationMode(.middle).help(guestPath)
                }
                if let badge {
                    Text(badge.label).font(.cc(.caption))
                        .foregroundStyle(badge.isError ? Palette.red : Palette.amber)
                        .help(badge.detail ?? "")
                }
            }
            .font(.cc(.footnote)).foregroundStyle(Palette.ink2)
            Spacer(minLength: 0)
            HStack(spacing: 14) {
                if case .needsReauthorization? = unavailable {
                    Button("重新授权") { reauthorizeFolder() }
                        .buttonStyle(.ccLink)
                        .fixedSize()
                        .gated(.addFolder, by: rt.overview, help: "重新授权原文件夹")
                        .disabled(!model.canPresentGlobalSheet)
                        .accessibilityHint("重新检查原位置，必要时选择文件夹")
                }
                actionButton("doc.on.doc", hovered: $copyHover, hoverColor: Palette.ink, hoverFill: 0.06) {
                    if CCCopyLink.copyText(guestPath) { model.showToast("已复制 \(guestPath)") }
                }
                .gated(.copyPath, by: rt.overview, help: "复制路径")
                .accessibilityLabel("复制路径")
                Button("移除授权") { model.removeFolder(folder, from: rt) }
                    .buttonStyle(.ccLinkQuiet)
                    .gated(.removeFolder, by: rt.overview, help: "停止共享，不删除 Mac 上的文件")
                    .accessibilityLabel("移除授权，\(name)")
                Button("在终端打开") {
                    if case .copyCommand(let command) = model.openOverviewProject(folder, in: rt) {
                        directoryCommand = command
                    }
                }
                .buttonStyle(.overviewAction)
                .disabled(unavailable != nil || !model.canOpenOverviewProject(folder, in: rt))
                .help(terminalHelp)
                .accessibilityLabel("在终端打开，\(name)")
                .popover(isPresented: Binding(get: { directoryCommand != nil }, set: { if !$0 { directoryCommand = nil } })) {
                    if let command = directoryCommand {
                        let chrome = TerminalChrome(palette: model.terminalPalette(appearanceIsDark: colorScheme == .dark))
                        TerminalCdCopyPane(chrome: chrome, command: command, copy: {
                            directoryCommand = nil
                            guard model.canOpenOverviewProject(folder, in: rt), rt.folderUnavailable(folder) == nil,
                                  TerminalSession.cdCommand(for: model.projectGuestPath(folder, in: rt)) == command else { return }
                            if model.copyTerminalDirectoryCommand(command) { model.setTab(.terminal) }
                        }, cancel: { directoryCommand = nil })
                        .presentationBackground(chrome.toolbar)
                    }
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .frame(minHeight: 65)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            .fill(hover ? Palette.controlSurface : .clear))
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .contextMenu {
            Button("在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.hostPath)])
            }
            .disabled(unavailable == .missing)
            Button("复制路径") {
                if CCCopyLink.copyText(guestPath) { model.showToast("已复制 \(guestPath)") }
            }
            .disabled(!rt.overview.isEnabled(.copyPath))
            switch unavailable {
            case .needsReauthorization, .missing:
                Button("重新授权…") { reauthorizeFolderWithPanel() }
                    .disabled(!canReauthorize)
            default:
                EmptyView()
            }
            Divider()
            Button("移除授权", role: .destructive) {
                model.removeFolder(folder, from: rt)
            }
            .disabled(!rt.overview.isEnabled(.removeFolder))
        }
    }

    enum ReauthorizeDecision: Equatable {
        case replace([AccountConfig.SharedFolder], updated: AccountConfig.SharedFolder)
        case alreadyInList
        case folderRemoved
        case needsSensitiveConfirmation(FolderPolicy.Warning)
        case blocked(String)
    }

    static func planReauthorization(
        existing folder: AccountConfig.SharedFolder,
        picked snap: FolderSnapshot,
        in folders: [AccountConfig.SharedFolder],
        shareRoot: String,
        samePath: Bool,
        dataRoot: String,
        home: String = NSHomeDirectory(),
        confirmedWarning: FolderPolicy.Warning? = nil
    ) -> ReauthorizeDecision {
        guard folders.contains(where: { $0 == folder && $0.hostPath.utf8.elementsEqual(folder.hostPath.utf8) })
        else { return .folderRemoved }
        let others = folders.filter { $0.id != folder.id }
        if others.contains(where: { FolderPolicy.normalize($0.hostPath) == snap.realPath }) {
            return .alreadyInList
        }
        if samePath, let issue = SamePathPolicy.validateCandidate(snap.realPath, existing: others) {
            return .blocked(issue.description)
        }
        let sameOriginalPath = snap.realPath.utf8.elementsEqual(folder.hostPath.utf8)
            && snap.realPath.utf8.elementsEqual(FolderPolicy.normalize(folder.hostPath).utf8)
        let preservedSensitiveAck: Bool
        if let warning = FolderPolicy.warning(for: snap, home: home, dataRoot: dataRoot) {
            if warning.isBlocking { return .blocked(warning.message) }
            guard (sameOriginalPath && folder.sensitiveAck) || confirmedWarning == warning else {
                return .needsSensitiveConfirmation(warning)
            }
            preservedSensitiveAck = true
        } else {
            preservedSensitiveAck = false
        }
        var updated = FolderPolicy.makeFolder(snap, existing: others, readOnly: folder.readOnly,
                                             sensitiveAck: preservedSensitiveAck,
                                             alias: folder.shareName, root: shareRoot)
        updated.id = folder.id
        let replaced = folders.map { $0.id == folder.id ? updated : $0 }
        return .replace(replaced, updated: updated)
    }

    private var canReauthorize: Bool {
        model.canPresentGlobalSheet && rt.overview.isEnabled(.addFolder) && model.runtime(rt.id) === rt
    }

    private func reauthorizeFolder() {
        guard canReauthorize else { return }
        guard let snap = try? FolderPolicy.inspectInPlace(rawPath: folder.hostPath) else {
            reauthorizeFolderWithPanel()
            return
        }
        applyReauthorization(snap, inPlace: true)
    }

    private func reauthorizeFolderWithPanel() {
        guard canReauthorize else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "重新授权"
        panel.message = AppModel.folderChooserAccessMessage
        let parent = URL(fileURLWithPath: folder.hostPath).deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: parent.path) {
            panel.directoryURL = parent
        }
        PanelPresenter.present(panel, over: AppDelegate.shared?.window) { response in
            guard response == .OK, let url = panel.url, canReauthorize else { return }
            do {
                applyReauthorization(try FolderPolicy.inspect(url.path))
            } catch {
                model.dialog = .error(UserErrorFormatter.message(error))
            }
        }
    }

    private func applyReauthorization(_ snap: FolderSnapshot, inPlace: Bool = false,
                                      confirmedWarning: FolderPolicy.Warning? = nil) {
        guard canReauthorize else { return }
        switch Self.planReauthorization(existing: folder, picked: snap, in: rt.config.sharedFolders,
                                        shareRoot: rt.config.shareRoot, samePath: rt.config.samePath,
                                        dataRoot: rt.paths.root.path, confirmedWarning: confirmedWarning) {
        case .folderRemoved:
            return
        case .alreadyInList:
            model.showToast("已在列表中")
        case .blocked(let message):
            model.dialog = .error(message)
        case .needsSensitiveConfirmation(let warning):
            guard let window = AppDelegate.shared?.window else {
                model.dialog = .error(warning.message)
                return
            }
            let alert = NSAlert()
            alert.messageText = "共享敏感目录？"
            alert.informativeText = snap.realPath + "\n" + warning.message
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "仍然共享").hasDestructiveAction = true
            PanelPresenter.present(alert, over: window) { response in
                guard response == .alertSecondButtonReturn else { return }
                applyReauthorization(snap, inPlace: inPlace, confirmedWarning: warning)
            }
        case .replace(let replaced, let updated):
            do {
                try rt.setFolders(replaced, reauthorizing: folder.id)
                model.showToast("已重新授权 \(Self.guestDisplayPath(rawGuestPath: model.projectGuestPath(updated, in: rt), samePath: rt.config.samePath))")
            } catch FolderCheckError.blocked(let warning) {
                model.dialog = .error(warning.message)
            } catch is FolderCheckError where inPlace {
                reauthorizeFolderWithPanel()
            } catch {
                model.dialog = .error(UserErrorFormatter.message(error))
            }
        }
    }

    private func actionButton(_ symbol: String, hovered: Binding<Bool>, hoverColor: SwiftUI.Color, hoverFill: Double,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.cc(.control, weight: .medium))
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: Radius.inline, style: .continuous).fill(
                    hovered.wrappedValue ? Palette.controlSurface : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(hovered.wrappedValue ? hoverColor : Palette.ink3)
        .onHover { hovered.wrappedValue = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered.wrappedValue)
    }
}

// MARK: 浏览器

/// 浏览器 and 终端 on a stopped account: the same words above the same 启动.
enum StoppedPage {
    static let title = "环境已关机"
    /// A fixed-network account with no network bound cannot start: the page asks to bind one instead.
    static let pendingTitle = "待绑定网络"
    static let bindTitle = "绑定网络"

    static func title(needsBinding: Bool) -> String { needsBinding ? pendingTitle : title }
    static func button(needsBinding: Bool) -> String { needsBinding ? bindTitle : "启动" }
}

extension View {
    /// 启动, or 绑定节点 for a pending fixed node (启动 would only be refused).
    func stoppedPageAction(_ rt: AccountRuntime, model: AppModel, titleColor: SwiftUI.Color) -> some View {
        modifier(StoppedPageAction(rt: rt, model: model, titleColor: titleColor))
    }
}

private struct StoppedPageAction: ViewModifier {
    @ObservedObject var rt: AccountRuntime
    let model: AppModel
    let titleColor: SwiftUI.Color

    func body(content: Content) -> some View {
        let pending = NodeWizard.needsBinding(rt)
        VStack(spacing: 14) {
            content
            Text(StoppedPage.title(needsBinding: pending))
                .font(.cc(.title, weight: .semibold))
                .foregroundStyle(titleColor)
            if pending {
                Button(StoppedPage.bindTitle) { model.sheet = .replaceNode(rt) }
                    .buttonStyle(.ccPrimary)
                    .gated(.network, by: rt.overview)
            } else {
                let refusal = rt.powerControl.startRefusal
                Button("启动") { model.powerToggle(rt) }
                    .buttonStyle(.ccPrimary)
                    .disabled(refusal != nil)
                    .help(refusal ?? "")
            }
        }
    }
}

/// Shared overlay for guest display workspaces (`BrowserView` and `DesktopAppWorkspace`):
/// disconnect scrim, floating IME bar, and bottom-trailing 中文输入 pill.
struct GuestSurfaceOverlay<Content: View>: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    var showsInteractiveChrome: Bool
    var showsDegradedBanner: Bool = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        ZStack(alignment: .bottom) {
            content()
            if showsInteractiveChrome, model.imeVisible, !rt.showsGuestNetworkScrim, rt.vmState == .running {
                IMEBar().padding(.bottom, 70)
            }
            if let scrimTitle = BrowserChrome.networkScrimTitle(for: rt.fixedNetworkDisplayState) {
                Text(scrimTitle)
                    .font(.cc(.title, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.ultraThinMaterial.opacity(0.6))
                    .background(Palette.displayVeil)
                    .allowsHitTesting(true)
            }
        }
        .background(Palette.canvas)
        .safeAreaInset(edge: .top, spacing: 0) {
            if showsDegradedBanner {
                BrowserDegradedBanner(rt: rt)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            // The pill sits above the ZStack, so it must go away with the guest network scrim (UX-1):
            // nothing on the blocked page may stay clickable except the workspace banner actions.
            // Placed at bottom-trailing (14pt inset) to stay clear of Chromium's top tab bar & window buttons.
            if showsInteractiveChrome,
               BrowserChrome.showsControls(vmRunning: rt.vmState == .running, disconnected: rt.showsGuestNetworkScrim) {
                Button { model.toggleIME() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "keyboard").font(.cc(.control))
                        Text("中文输入").fixedSize(horizontal: true, vertical: false)
                    }
                    .font(.cc(.caption))
                    .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.ccLink)
                .fixedSize(horizontal: true, vertical: false)
                .help("页面内可直接输入中文；⌘⇧I 可打开独立输入条")
                .padding(.horizontal, 12).padding(.vertical, 5)
                .modifier(BrowserControlsPillModifier())
                .padding(.bottom, 14).padding(.trailing, 14)
            }
        }
    }
}

struct BrowserView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    private var showsDegradedBanner: Bool { Self.showsDegradedBanner(for: rt, in: model) }

    static func showsDegradedBanner(for rt: AccountRuntime, in model: AppModel) -> Bool {
        let workspaceBannerActive =
            (model.gatewayRestartRequired.contains(rt.id) && rt.vmState == .running)
            || WorkspaceBanner.pick(for: rt,
                                    baseNeedsSetup: model.baseNeedsSetup, hostSpace: model.hostDiskSpaceWarning) != nil
        let desktopAppOverlay: Bool
        if case .app = rt.desktopAppProjection.focus {
            desktopAppOverlay = true
        } else {
            desktopAppOverlay = false
        }
        let bootOverlayActive = rt.workspaceBootOverlay(for: .browser) != nil || desktopAppOverlay
        return BrowserChrome.showsDegradedBanner(
            vmState: rt.vmState,
            phase: rt.phase,
            mode: rt.mode,
            pendingBinding: NodeWizard.needsBinding(rt),
            networkDegraded: rt.networkDegraded,
            showsDisconnect: rt.showsGuestNetworkScrim,
            awaitingStartup: rt.awaitingGuestStartup,
            bootOverlayActive: bootOverlayActive,
            workspaceBannerActive: workspaceBannerActive,
            dismissed: rt.isDegradedNetworkBannerDismissed
        )
    }

    var body: some View {
        let isAppFocused: Bool = {
            if case .app = rt.desktopAppProjection.focus { return true }
            return false
        }()
        GuestSurfaceOverlay(rt: rt, showsInteractiveChrome: rt.vmState == .running && !isAppFocused,
                            showsDegradedBanner: showsDegradedBanner) {
            if rt.vmState == .stopped {
                Image(systemName: "globe")
                    .font(.cc(.hero, weight: .light))
                    .foregroundStyle(Palette.ink3)
                    .accessibilityHidden(true)
                    .stoppedPageAction(rt, model: model, titleColor: Palette.ink)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.canvas)
            } else if isAppFocused {
                if model.desktopCoordinator.hasBrowserFocusSwitchFailure(for: rt) {
                    BrowserFocusFallbackView(rt: rt)
                } else {
                    BootOverlay(text: "正在准备…")
                }
            } else {
                GuestDisplayRepresentable(rt: rt, tab: .browser)
            }
        }
    }
}

/// Lowest-priority dismissible amber banner on the browser tab for active high-frequency upstream failures.
struct BrowserDegradedBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    static let message = "当前网络连接不稳定，网页加载可能变慢或中断"

    var body: some View {
        HStack(spacing: 10) {
            WarnIcon()
            Text(Self.message)
                .font(.cc(.footnote))
                .foregroundStyle(Palette.natText)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Button(rt.checking ? "检测中…" : "检测") {
                    NodeProbeButton.runRecheck(for: rt, model: model)
                }
                .buttonStyle(CCLinkButtonStyle(tint: Palette.amberButton))
                .fixedSize()
                .gated(.probe, by: rt.overview)
                Button("更换网络") { model.sheet = .replaceNode(rt) }
                    .buttonStyle(.cc)
                    .fixedSize()
                    .gated(.network, by: rt.overview)
                Button { rt.dismissDegradedNetworkBanner() } label: {
                    Image(systemName: "xmark").font(.cc(.control, weight: .medium))
                }
                .buttonStyle(IconButtonStyle())
                .help("关闭提示")
                .accessibilityLabel("关闭提示")
            }
            .fixedSize()
        }
        .workspaceBanner(background: Palette.natBg, divider: Palette.natBorder)
    }
}

/// What the browser page shows on top of the guest display.
enum BrowserChrome {
    /// Scrim label covering the guest display whenever fixed-node networking is blocked.
    static func networkScrimTitle(for displayState: AccountRuntime.FixedNetworkDisplayState) -> String? {
        switch displayState {
        case .none: return nil
        case .wakeVerifying: return WakeVerifyingBanner.message
        case .connecting: return ConnectingBanner.message
        case .disconnected: return AccountPhase.pausedDisconnected.label
        }
    }

    /// 中文输入 pill: only on a running VM whose page is not under the guest network scrim.
    static func showsControls(vmRunning: Bool, disconnected: Bool) -> Bool { vmRunning && !disconnected }

    /// Lowest-priority browser amber banner: active high-frequency upstream failure on a running, online
    /// bound environment, never overriding disconnect/startup/stopped overlays or higher-priority banners.
    static func showsDegradedBanner(
        vmState: AccountRuntime.VMState,
        phase: AccountPhase,
        mode: NetworkMode,
        pendingBinding: Bool = false,
        networkDegraded: Bool,
        showsDisconnect: Bool = false,
        awaitingStartup: Bool = false,
        bootOverlayActive: Bool = false,
        workspaceBannerActive: Bool = false,
        dismissed: Bool = false
    ) -> Bool {
        guard vmState == .running,
              phase == .online,
              mode == .fixedNode,
              !pendingBinding,
              networkDegraded,
              !showsDisconnect,
              !awaitingStartup,
              !bootOverlayActive,
              !workspaceBannerActive,
              !dismissed else {
            return false
        }
        return true
    }
}

private struct BrowserControlsPillModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: .capsule)
        } else {
            content
                .background(Capsule().fill(.regularMaterial))
                .hairlineBorder(Capsule(), Palette.hairline2)
                .shadow(color: Palette.workspaceControlShadow, radius: 8, x: 0, y: 2)
        }
    }
}

private struct BrowserFocusFallbackView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "globe")
                .font(.cc(.hero, weight: .light))
                .foregroundStyle(Palette.ink3)
                .accessibilityHidden(true)
            Text("未能切换到浏览器")
                .font(.cc(.title, weight: .semibold))
                .foregroundStyle(Palette.ink)
            Text("桌面应用窗口仍在前台，可重试切换或返回应用。")
                .font(.cc(.footnote))
                .foregroundStyle(Palette.ink2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            HStack(spacing: 10) {
                Button("返回应用") {
                    model.setTab(.application)
                }
                .buttonStyle(.cc)
                .disabled(!model.canSelectWorkspaceTab(.application))
                Button("重试") {
                    model.desktopCoordinator.focusDesktopWorkspace(.browser, in: rt)
                }
                .buttonStyle(.ccPrimary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.canvas)
    }
}

struct GuestDisplayRepresentable: NSViewRepresentable {
    @ObservedObject var rt: AccountRuntime
    var tab: AppModel.Tab = .application

    func makeNSView(context: Context) -> GuestDisplayHost {
        GuestDisplayHost(runtime: rt, sourceTab: tab)
    }

    func updateNSView(_ host: GuestDisplayHost, context: Context) {
        host.bind(runtime: rt, sourceTab: tab)
    }

    static func dismantleNSView(_ host: GuestDisplayHost, coordinator: ()) {
        host.dismantle()
    }
}

/// Native text field so the macOS IME works; Enter (after composition) sends `paste_text`.
struct IMEBar: View {
    @EnvironmentObject var model: AppModel
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            TextField("", text: $text, prompt: Text("输入后回车").foregroundStyle(Palette.placeholder))
                .textFieldStyle(.plain)
                .font(.cc(.emphasis))
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(RoundedRectangle(cornerRadius: Radius.field, style: .continuous).fill(Palette.cardSurface))
                .hairlineBorder(RoundedRectangle(cornerRadius: Radius.field, style: .continuous), Palette.hairline2)
                .focused($focused)
                .onSubmit {
                    let t = text.trimmingCharacters(in: .newlines)
                    text = ""
                    if t.isEmpty { model.closeIME() } else { model.sendIME(t) }
                }
                .onExitCommand { model.closeIME() }
            Button { model.closeIME() } label: {
                Image(systemName: "xmark").font(.cc(.control, weight: .medium))
            }
            .buttonStyle(IconButtonStyle())
            .help("关闭 (Esc)")
            .accessibilityLabel("关闭输入条")
        }
        .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 10)
        .frame(width: 480)
        .background(
            RoundedRectangle(cornerRadius: Radius.field, style: .continuous)
                .fill(.regularMaterial)
        )
        .hairlineBorder(RoundedRectangle(cornerRadius: Radius.field, style: .continuous), Palette.accent, width: 1)
        .shadow(color: Palette.imeShadow, radius: 22, x: 0, y: 12)
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
}

// MARK: 终端

/// What a first `claude` run asks for (Issue #11). Frozen (docs/ux/README.md §4): not shown above the
/// terminal nor on the 新建账号 ready page — Claude Code's own screen asks for the theme and the login.
enum ClaudeLoginGuide {
    static let firstRun = "首次运行 Claude Code 时，在终端按回车接受默认主题，再选择已有的 Claude 订阅账号登录，等待内置浏览器自动打开即可。"
}

@MainActor
final class TerminalFontPreference: ObservableObject {
    static let shared = TerminalFontPreference()
    static let defaultSize: CGFloat = CCType.body.size
    static let range: ClosedRange<CGFloat> = 10...24
    private static let defaultsKey = "cchouse.terminal.fontSize"

    private let defaults: UserDefaults
    @Published private(set) var size: CGFloat

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.double(forKey: Self.defaultsKey)
        if stored > 0 {
            self.size = Self.clamp(CGFloat(stored))
        } else {
            self.size = Self.defaultSize
        }
    }

    func zoomIn() { update(size + 1) }
    func zoomOut() { update(size - 1) }
    func reset() { update(Self.defaultSize) }

    private func update(_ next: CGFloat) {
        let clamped = Self.clamp(next)
        guard clamped != size else { return }
        size = clamped
        defaults.set(Double(clamped), forKey: Self.defaultsKey)
    }

    private static func clamp(_ value: CGFloat) -> CGFloat {
        min(max(value.rounded(), range.lowerBound), range.upperBound)
    }
}

struct TerminalTabView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    @ObservedObject private var fontPref = TerminalFontPreference.shared
    @Environment(\.colorScheme) private var colorScheme

    @ObservedObject private var session: TerminalSession

    init(rt: AccountRuntime) {
        self.rt = rt
        self.session = rt.terminal
    }

    /// 偏好设置「终端配色」 resolved against the window's appearance; recomputed when either changes.
    private var chrome: TerminalChrome {
        TerminalChrome(palette: model.terminalPalette(appearanceIsDark: colorScheme == .dark))
    }

    var body: some View {
        if rt.vmState == .stopped {
            stopped
        } else {
            terminal
        }
    }

    /// Mirrors the browser's 已关机 page, on the terminal's canvas.
    private var stopped: some View {
        let chrome = chrome
        return Image(systemName: "terminal")
            .font(.cc(.hero, weight: .light))
            .foregroundStyle(chrome.overlay.opacity(0.45))
            .accessibilityHidden(true)
            .stoppedPageAction(rt, model: model, titleColor: chrome.ink)
            .environment(\.colorScheme, chrome.colorScheme)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(chrome.canvas)
    }

    private var options: some View {
        Menu {
            Button("终端设置") { model.presentGlobalSheet(.preferences) }
            if model.cliInstalled {
                Button("复制终端命令") { model.performMoreMenuAction(.copyCommand, for: rt) }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
        }
        .menuIndicator(.hidden)
        .accessibilityIdentifier("terminal.options")
        .accessibilityLabel("终端选项").help("终端选项")
        .disabled(!model.canPresentGlobalSheet)
    }

    private var status: some View {
        TerminalToolbarStatus(terminal: session, externalSessions: rt.externalSessions, chrome: chrome)
            .fixedSize()
    }

    private var terminal: some View {
        let chrome = chrome
        let surface = TerminalRepresentable(session: rt.terminal, palette: chrome.palette, fontSize: fontPref.size)
            .padding(.horizontal, 18).padding(.vertical, 17)
            .background(chrome.canvas)
            .background(TerminalZoomKeyMonitor(
                enabled: { [weak model] in model?.sheet == nil && model?.dialog == nil },
                onZoomIn: { fontPref.zoomIn() },
                onZoomOut: { fontPref.zoomOut() },
                onReset: { fontPref.reset() }
            ))
        return Group {
            if #available(macOS 15, *) {
                surface.toolbar {
                    ToolbarItem(placement: .navigation) {
                        TerminalDirectoryMenu(rt: rt, terminal: session, chrome: chrome)
                            .terminalToolbarControl(chrome)
                    }
                    // Keep the center slot stable while the shell connects or changes directory.
                    // Removing it would reflow the navigation item and shift the folder icon.
                    if #available(macOS 26, *) {
                        ToolbarItem(placement: .status) {
                            status.frame(minWidth: 1, minHeight: 1)
                        }
                        .sharedBackgroundVisibility(.hidden)
                    } else if session.connecting || session.ended != nil || rt.externalSessions > 0 {
                        ToolbarItem(placement: .status) { status }
                    }
                    ToolbarItem(placement: .primaryAction) { options.terminalToolbarControl(chrome) }
                }
            } else {
                // macOS 14 has no NSHostingController scene toolbar bridge.
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        TerminalDirectoryMenu(rt: rt, terminal: rt.terminal, chrome: chrome)
                        Spacer()
                        TerminalToolbarStatus(terminal: rt.terminal, externalSessions: rt.externalSessions, chrome: chrome)
                        options.menuStyle(.borderlessButton).fixedSize()
                    }
                    .padding(.horizontal, 18)
                    .frame(height: 38)
                    .background(chrome.toolbar)
                    .overlay(alignment: .bottom) { Rectangle().fill(chrome.overlay.opacity(0.07)).frame(height: 0.5) }
                    .environment(\.colorScheme, chrome.colorScheme)
                    surface
                }
            }
        }
        .onAppear { rt.terminal.openIfNeeded() }
        .onChange(of: rt.vmState) { _, s in
            if s == .running { rt.terminal.openIfNeeded() }
        }
    }
}

private extension View {
    // Glass provides its own contrast. Earlier toolbars sit directly on the terminal canvas.
    @ViewBuilder func terminalToolbarControl(_ chrome: TerminalChrome) -> some View {
        if #available(macOS 26, *) {
            self
        } else {
            self.foregroundStyle(chrome.ink).environment(\.colorScheme, chrome.colorScheme)
        }
    }
}

struct TerminalToolbarStatus: View {
    @ObservedObject var terminal: TerminalSession
    let externalSessions: Int
    let chrome: TerminalChrome

    // The status is drawn directly over the terminal, which can use the opposite App appearance.
    var body: some View {
        HStack(spacing: 10) {
            if !terminal.isLive, !terminal.connecting,
               let status = TerminalSession.endedStatus(terminal.ended, launch: terminal.launch) {
                Text(status)
                    .font(.cc(.caption))
                    .foregroundStyle(chrome.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 150)
                    .help(status)
                Button("新开终端") { terminal.openNewShell() }
                    .buttonStyle(.cc)
                    .controlSize(.small)
                    .help("打开普通登录 Shell，不会重新运行上一条命令")
            }
            if terminal.connecting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在连接终端…")
                        .font(.cc(.caption))
                        .foregroundStyle(chrome.ink2)
                }
            }
            if externalSessions > 0 {
                Text("+\(externalSessions) 外部会话")
                    .font(.cc(.caption))
                    .foregroundStyle(chrome.ink2)
            }
        }
        .environment(\.colorScheme, chrome.colorScheme)
    }
}

/// Captures ⌘+ / ⌘- / ⌘0 while the built-in terminal is mounted in the key window (without colliding with
/// 窗口 → cchouse 主窗口 ⌘0 when the terminal is not active).
private struct TerminalZoomKeyMonitor: NSViewRepresentable {
    let enabled: () -> Bool
    let onZoomIn: () -> Void
    let onZoomOut: () -> Void
    let onReset: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        update(view)
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        update(view)
    }

    private func update(_ view: MonitorView) {
        view.enabled = enabled
        view.onZoomIn = onZoomIn
        view.onZoomOut = onZoomOut
        view.onReset = onReset
    }

    final class MonitorView: NSView {
        var enabled: () -> Bool = { false }
        var onZoomIn: () -> Void = {}
        var onZoomOut: () -> Void = {}
        var onReset: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let win = self.window, win.isKeyWindow, self.enabled() else { return event }
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                guard flags.contains(.command), !flags.contains(.option), !flags.contains(.control) else { return event }
                switch event.charactersIgnoringModifiers {
                case "=", "+":
                    self.onZoomIn()
                    return nil
                case "-", "_":
                    self.onZoomOut()
                    return nil
                case "0":
                    self.onReset()
                    return nil
                default:
                    return event
                }
            }
        }

        private func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

/// Let the window toolbar draw the button exactly once. Bound only the text so
/// the folder and disclosure symbols stay visible for long guest paths.
struct TerminalDirectoryMenu: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    @ObservedObject var terminal: TerminalSession
    let chrome: TerminalChrome
    @State private var open = false
    @State private var copyCommand: String?

    private var currentPath: String { terminal.cwd ?? "~" }
    private var displayLabel: String {
        if currentPath == "~" { return "~" }
        return FolderPolicy.guestDisplay(currentPath)
    }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                Text(displayLabel)
                    .font(.cc(.footnote, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 196)
                Image(systemName: "chevron.down")
                    .font(.cc(.inline, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 5)
            .fixedSize()
        }
        .help(displayLabel)
        .accessibilityLabel("终端目录")
        .accessibilityValue(displayLabel)
        .accessibilityIdentifier("terminal.directory")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            Group {
                if let command = copyCommand {
                    TerminalCdCopyPane(chrome: chrome, command: command, copy: {
                        open = false
                        model.copyTerminalDirectoryCommand(command)
                    }, cancel: { open = false })
                } else {
                    rows
                }
            }
            .environment(\.colorScheme, chrome.colorScheme)
            .presentationBackground(chrome.toolbar)
        }
        .onChange(of: open) { _, isOpen in if !isOpen { copyCommand = nil } }
    }

    /// A live or connecting terminal is never typed into (#549): the menu turns into the copy pane.
    private func pick(_ outcome: TerminalSession.ChangeDirectoryOutcome) {
        if case .copyCommand(let command) = outcome { copyCommand = command } else { open = false }
    }

    /// Design order: ~/share/<alias> entries, separator, ~（客机家目录）. The popover takes the
    /// toolbar's color so custom palettes keep their ink readable.
    private var rows: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !rt.config.sharedFolders.isEmpty {
                TerminalDirRow(chrome: chrome, label: FolderPolicy.guestDisplay(rt.config.shareRoot), selected: currentPath == rt.config.shareRoot) {
                    pick(model.changeTerminalDirectory(rt.config.shareRoot, in: rt))
                }
                // Mac folder name first (aliases like ~/share/----- are hard to tell apart), guest path below.
                ForEach(model.terminalProjects(in: rt)) { project in
                    TerminalDirRow(chrome: chrome, label: project.name, detail: FolderPolicy.guestDisplay(project.path),
                                   status: project.unavailable?.label, selected: currentPath == project.path) {
                        pick(model.openTerminalProject(project.folder, in: rt))
                    }
                    .disabled(project.unavailable != nil)
                    .help(project.unavailable?.detail ?? FolderPolicy.display(project.folder.hostPath))
                }
                Rectangle().fill(chrome.overlay.opacity(0.10)).frame(height: 0.5).padding(.horizontal, 8).padding(.vertical, 3)
            }
            TerminalDirRow(chrome: chrome, label: "~", selected: currentPath == "~") {
                pick(model.changeTerminalDirectory("~", in: rt))
            }
        }
        .padding(5)
        .frame(minWidth: 200, maxWidth: 360)
    }
}

/// Shown instead of the directory rows when the terminal is in use: the exact `cd` line and an
/// explicit 「复制命令」. Nothing reaches the terminal from here.
struct TerminalCdCopyPane: View {
    static let title = "终端正在使用，不会自动输入"
    static let detail = "复制后回到命令提示符粘贴并回车。"
    static let copyTitle = "复制命令"

    var chrome: TerminalChrome
    var command: String
    var copy: () -> Void
    var cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(Self.title)
                .font(.cc(.footnote, weight: .semibold))
                .foregroundStyle(chrome.ink)
            Text(Self.detail)
                .font(.cc(.caption))
                .foregroundStyle(chrome.ink2)
            Text(command)
                .font(.cc(.footnote, design: .monospaced))
                .foregroundStyle(chrome.ink)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .padding(.horizontal, 8).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Radius.inline, style: .continuous)
                    .fill(chrome.overlay.opacity(0.07)))
            HStack(spacing: 8) {
                Spacer()
                Button("取消", action: cancel).buttonStyle(.cc).keyboardShortcut(.cancelAction)
                Button(Self.copyTitle, action: copy).buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
        .frame(width: 320)
    }
}

private struct TerminalDirRow: View {
    var chrome: TerminalChrome
    var label: String
    var detail: String? = nil
    var status: String? = nil
    var selected: Bool
    var action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.cc(.inline, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 12)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .font(.cc(.footnote, design: detail == nil ? .monospaced : .default))
                        .foregroundStyle(chrome.ink)
                    if let detail {
                        Text(detail)
                            .font(.cc(.micro, design: .monospaced))
                            .foregroundStyle(chrome.ink2)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .opacity(enabled ? 1 : 0.45)
                Spacer(minLength: 8)
                if let status {
                    Text(status).font(.cc(.caption)).foregroundStyle(Palette.amber).fixedSize()
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: Radius.inline, style: .continuous)
                    .fill(hovered && enabled ? chrome.overlay.opacity(0.10) : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: Radius.inline, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

struct TerminalRepresentable: NSViewRepresentable {
    let session: TerminalSession
    let palette: TerminalPalette
    var fontSize: CGFloat = TerminalFontPreference.defaultSize

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        updateNSView(container, context: context)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        session.apply(palette) // no-op unless 外观 or 终端配色 changed
        let v = session.view
        if v.font.pointSize != fontSize {
            v.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        }
        // The session swaps in a new connection's view itself; this only (re)mounts the current one.
        session.mount(in: container)
    }
}

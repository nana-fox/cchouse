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

    /// From this canvas width the node and Claude cards sit side by side at equal height (2+1).
    static let twoColumnMinWidth: CGFloat = 760

    var body: some View {
        let twoColumn = canvasWidth >= Self.twoColumnMinWidth
        ScrollView {
            VStack(spacing: 16) {
                if model.baseAvailable, !model.claudeCache.isInstalled, !model.baseSetup.isWorking {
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
                let application = model.desktopRow(for: rt)
                if application != nil || ExtensionsCard.isShown(library: model.store.pluginLibrary, preview: extensionsPreview) {
                    ExtensionsCard(rt: rt, preview: extensionsPreview, application: application)
                }
            }
            .frame(maxWidth: twoColumn ? 860 : 700)
            .padding(.horizontal, 36).padding(.top, 24).padding(.bottom, 36)
            .frame(maxWidth: .infinity)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { canvasWidth = $0 }
        .background(Palette.canvas)
        .onAppear { rt.refreshClaudeStatus() }
    }

    static let restorePendingNote = "备份恢复未完成，登录态可能缺失。可删除此账号后重新恢复。"
}

extension AccountRuntime {
    /// 概览's control gate, from the same refusal the backend answers with.
    var overview: OverviewSpec { .derive(lifecycleRefusal: lifecycleRefusal, checking: checking) }
}

private extension View {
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
            Image(systemName: icon).font(.system(size: 13, weight: .semibold)).foregroundStyle(failed ? Palette.red : Palette.accent)
            VStack(alignment: .leading, spacing: 6) {
                Text(text).font(.system(size: 12.5)).foregroundStyle(failed ? Palette.red : Palette.ink2)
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
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.infoBg))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.infoBorder, lineWidth: 0.5))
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
    @ViewBuilder var actions: Actions
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .tracking(0.2)
                    .foregroundStyle(Palette.ink3)
                Spacer()
                actions
            }
            .frame(minHeight: 26)
            .padding(.bottom, 12)
            content
            if fillHeight {
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: fillHeight ? .infinity : nil, alignment: .topLeading)
        .padding(.horizontal, 22).padding(.vertical, 20)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Palette.cardSurface)
        )
        .hairlineBorder(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct ClaudeCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    var compact: Bool = false
    /// Snapshot tests render a running account's card without booting a VM.
    var preview: Preview?

    struct Preview {
        var vmState: AccountRuntime.VMState
        var status: ClaudeStatus?
    }

    var body: some View {
        let s = preview?.status ?? rt.claude
        let spec = ClaudeCardSpec.derive(status: s, vmState: preview?.vmState ?? rt.vmState, mode: rt.mode,
                                         needsBinding: NodeWizard.needsBinding(rt), loadError: rt.claudeStatusError)
        Card(label: "Claude 账号", fillHeight: compact) {
            if spec.body == .account, let s {
                Text(Fmt.relative(s.fetchedAt) == "刚刚" ? "刚刚更新" : Fmt.relative(s.fetchedAt))
                    .font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
            } else if let header = spec.header {
                // Same place as the timestamp, so it reads as where this account comes from.
                Text(header).font(.system(size: 11.5)).foregroundStyle(Palette.ink3).lineLimit(1)
            }
        } content: {
            switch spec.body {
            case .account:
                if let s {
                    HStack(alignment: .center, spacing: 8) {
                        Text(s.email ?? "已登录")
                            .font(.system(size: compact ? 15.5 : 16, weight: .semibold))
                            .tracking(-0.2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let plan = s.plan {
                            PlanBadge(plan: plan)
                        }
                        Spacer(minLength: 0)
                    }
                    // Usage is reported by Claude Code itself: until it has run once both bars read 「—」.
                    if compact {
                        VStack(spacing: 12) {
                            QuotaBar(name: "5 小时额度", pct: s.rate5hPct, reset: s.rate5hReset, compact: true)
                            QuotaBar(name: "7 天额度", pct: s.rate7dPct, reset: s.rate7dReset, compact: true)
                        }
                        .padding(.top, 16)
                    } else {
                        HStack(spacing: 24) {
                            QuotaBar(name: "5 小时额度", pct: s.rate5hPct, reset: s.rate5hReset)
                            QuotaBar(name: "7 天额度", pct: s.rate7dPct, reset: s.rate7dReset)
                        }
                        .padding(.top, 16)
                    }
                }
            case .browserSession:
                // Display only: Claude Code stays logged out, so nothing here prompts an authorization.
                HStack(alignment: .center, spacing: 8) {
                    Text(spec.text)
                        .font(.system(size: compact ? 15.5 : 16, weight: .semibold)).tracking(-0.2)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let plan = spec.badge {
                        // The capsule keeps its width; a long email is the one that truncates.
                        PlanBadge(plan: plan).layoutPriority(1)
                    }
                    Spacer(minLength: 0)
                }
            case .note(let text):
                // 未联网 / 待绑定节点 is said once, on the 网络 card below; this card only says what unlocks a login.
                let note = Text(text).font(.system(size: 13.5)).foregroundStyle(Palette.ink2)
                // `claude` in the terminal starts the OAuth loop: link → this account's browser → back here.
                let login = Button("登录") { model.loginInTerminal(rt) }.buttonStyle(.ccPrimary)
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

/// The plan capsule shared by Claude Code and browser accounts.
struct PlanBadge: View {
    var plan: String

    var body: some View {
        Text(plan).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.ink2)
            .padding(.horizontal, 8).frame(height: 20)
            .background(Capsule().fill(Palette.planBadge))
    }
}

struct QuotaBar: View {
    var name: String
    var pct: Double?
    var reset: String?
    var compact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(name).foregroundStyle(Palette.ink2).font(.system(size: 12, weight: .medium))
                if compact {
                    Text(pct.map { "\(Int($0.rounded()))%" } ?? "—")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Palette.ink)
                }
                Spacer(minLength: 8)
                Text(Fmt.resetLabel(reset) ?? "").font(.system(size: 11.5)).foregroundStyle(Palette.ink3).lineLimit(1)
            }
            if !compact {
                Text(pct.map { "\(Int($0.rounded()))%" } ?? "—")
                    .font(.system(size: 22, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Palette.ink)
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
            Card(label: "网络出口", fillHeight: compact) {
                ProgressView().controlSize(.small)
            } content: {
                Text(AccountRuntime.fixedNodeBindingStatus).font(.system(size: 18, weight: .semibold))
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
        shortCard("未联网", color: Palette.ink)
    }

    /// 本机网络 (VZNAT): a neutral state, with 绑定节点 one click away.
    private var hostDirectCard: some View {
        shortCard("本机网络", color: rt.phase == .stopped ? Palette.ink3 : Palette.ink)
    }

    private func shortCard(_ title: String, color: SwiftUI.Color) -> some View {
        let state = Text(title)
            .font(.system(size: 18, weight: .semibold)).tracking(-0.27)
            .foregroundStyle(color)
        return Card(label: "网络出口", fillHeight: compact) {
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

    private var fixedCard: some View {
        let probe = rt.displayedProbe
        let pending = NodeWizard.needsBinding(rt)
        return Card(label: "网络出口", fillHeight: compact) {
            HStack(spacing: 8) {
                if !pending {
                    Text(probe.map { Fmt.relative($0.checkedAt) } ?? "未检测")
                        .font(.system(size: 12)).foregroundStyle(Palette.ink3)
                    if rt.phase == .online { NodeProbeButton(rt: rt) }
                }
                networkButton
            }
        } content: {
            let endpointTooltip = pending ? nil : rt.config.proxy?.endpointLabel
            let detailTooltip = [endpointTooltip, probe.map { "\($0.latencyMs)ms" }]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            if compact {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(pending ? "待绑定代理" : (rt.showsDisconnect ? AccountPhase.pausedDisconnected.label : (probe?.ip ?? "—")))
                            .font(.system(size: pending ? 18 : 26, weight: pending ? .semibold : .medium, design: pending ? .default : .monospaced))
                            .monospacedDigit()
                            .tracking(pending ? -0.27 : -0.7)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(pending || rt.phase == .stopped ? Palette.ink3 : Palette.ink)
                        Text(pending ? "绑定后即可启动" : [rt.city, probe?.isp, rt.isTwoHop ? "经中转" : nil]
                            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.system(size: 12.5)).foregroundStyle(Palette.ink2)
                            .lineLimit(1)
                    }
                    if !pending, let probe, !rt.showsDisconnect {
                        Spacer(minLength: 14)
                        Rectangle().fill(Palette.hairline).frame(height: 0.5).padding(.bottom, 12)
                        HStack(alignment: .center) {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("延迟").font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
                                Text("\(probe.latencyMs)")
                                    .font(.system(size: 16, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(rt.phase == .stopped ? Palette.ink3 : Palette.ink)
                                Text("ms").font(.system(size: 11.5)).foregroundStyle(Palette.ink2)
                            }
                            Spacer(minLength: 8)
                            RouteHopsIndicator(twoHop: rt.isTwoHop, active: rt.phase == .online)
                        }
                    }
                }
                .help(detailTooltip)
            } else {
                HStack(alignment: .center, spacing: 24) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(pending ? "待绑定代理" : (rt.showsDisconnect ? AccountPhase.pausedDisconnected.label : (probe?.ip ?? "—")))
                            .font(.system(size: pending ? 18 : 30, weight: pending ? .semibold : .medium, design: pending ? .default : .monospaced))
                            .monospacedDigit()
                            .tracking(pending ? -0.27 : -0.8)
                            .foregroundStyle(pending || rt.phase == .stopped ? Palette.ink3 : Palette.ink)
                        Text(pending ? "绑定后即可启动" : [rt.city, probe?.isp, rt.isTwoHop ? "经中转" : nil]
                            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.system(size: 12.5)).foregroundStyle(Palette.ink2)
                    }
                    Spacer(minLength: 16)
                    if !pending, let probe, !rt.showsDisconnect {
                        VStack(alignment: .trailing, spacing: 8) {
                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text("\(probe.latencyMs)")
                                    .font(.system(size: 22, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(rt.phase == .stopped ? Palette.ink3 : Palette.ink)
                                Text("ms")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Palette.ink2)
                            }
                            RouteHopsIndicator(twoHop: rt.isTwoHop, active: rt.phase == .online)
                        }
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
        VStack(alignment: .center, spacing: 4) {
            HStack(spacing: 0) {
                ForEach(Array(stops.enumerated()), id: \.offset) { idx, _ in
                    Circle()
                        .fill(active ? (idx == stops.count - 1 ? Palette.green : Palette.ink2) : Palette.grayDot)
                        .frame(width: 5, height: 5)
                    if idx < stops.count - 1 {
                        Rectangle()
                            .fill(Palette.hairline2)
                            .frame(width: 22, height: 1)
                    }
                }
            }
            HStack(spacing: twoHop ? 9 : 14) {
                ForEach(stops, id: \.self) { label in
                    Text(label)
                        .font(.system(size: 10))
                        .foregroundStyle(Palette.ink3)
                }
            }
        }
    }
}

/// Fixed-node health checks can update diagnostics or pause the connection.
struct NodeProbeButton: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        Button(rt.checking ? "检测中…" : "检测") {
            rt.recheck { err in model.showToast(err ?? "检测正常") }
        }
        .buttonStyle(.ccLink)
        .gated(.probe, by: rt.overview)
    }
}

struct FoldersCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        Card(label: "项目文件夹") {
            HStack(spacing: 14) {
                Toggle(isOn: Binding(get: { rt.config.samePath }, set: { model.setSamePath($0, for: rt) })) {
                    Text("Mac 同路径").font(.system(size: 12)).foregroundStyle(Palette.ink2)
                }
                .toggleStyle(.checkbox).controlSize(.small)
                .gated(.samePath, by: rt.overview, help: "在账号环境内使用与 Mac 相同的绝对路径（支持 Git worktree）")
                Button { model.pickFolder(for: rt) } label: { Label("添加", systemImage: "plus") }
                    .buttonStyle(.ccLink)
                    .gated(.addFolder, by: rt.overview)
            }
        } content: {
            if rt.config.sharedFolders.isEmpty {
                let text = rt.restoredFolderNames.isEmpty
                    ? "暂无文件夹"
                    : "暂无文件夹（原备份含：\(rt.restoredFolderNames.joined(separator: "、"))，可按需重新添加）"
                Text(text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Palette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 2)
            } else {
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

/// `.folder-row`: Mac path → ~/share/<alias>, copy-guest-path and remove buttons (撤销 in toast).
struct FolderRow: View {
    @EnvironmentObject var model: AppModel
    var folder: AccountConfig.SharedFolder
    @ObservedObject var rt: AccountRuntime
    @State private var hover = false
    @State private var copyHover = false
    @State private var delHover = false

    private var guestPath: String { FolderPolicy.guestDisplay(model.projectGuestPath(folder, in: rt)) }

    private var hostDisplayPath: String {
        #if DEBUG
        if let path = model.previewGuestSamePath(folder) {
            return "~" + path.dropFirst("/Users/example".count)
        }
        #endif
        return FolderPolicy.display(folder.hostPath)
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 9) {
                FolderIcon()
                Text(hostDisplayPath)
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1).truncationMode(.middle)
                    .help(hostDisplayPath)
                Image(systemName: "arrow.right")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Palette.ink3)
                Text(guestPath)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Palette.ink2)
                    .lineLimit(1).truncationMode(.middle)
                    .help(guestPath)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Palette.pillSurface))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Palette.hairline, lineWidth: 0.5))
                switch rt.folderUnavailable(folder) {
                case .missing?:
                    Text("已不存在").font(.system(size: 11)).foregroundStyle(Palette.amber).fixedSize()
                case .needsReauthorization(let issue)?:
                    Text("需重新授权").font(.system(size: 11)).foregroundStyle(Palette.red).help(issue).fixedSize()
                case .samePathPending(let issue?)?:
                    Text("同路径未就绪").font(.system(size: 11)).foregroundStyle(Palette.amber).help(issue).fixedSize()
                default:
                    EmptyView()
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 2) {
                actionButton("doc.on.doc", hovered: $copyHover, hoverColor: Palette.ink, hoverFill: 0.06) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(guestPath, forType: .string)
                    model.showToast("已复制 \(guestPath)")
                }
                .gated(.copyPath, by: rt.overview, help: "复制路径")
                .accessibilityLabel("复制路径")
                // Always visible (quiet ink3), brighter on hover: never hidden until hovered.
                actionButton("xmark", hovered: $delHover, hoverColor: Palette.ink, hoverFill: 0.06) {
                    model.removeFolder(folder, from: rt)
                }
                .gated(.removeFolder, by: rt.overview, help: "移除")
                .accessibilityLabel("移除")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8.5)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(hover ? Palette.controlSurface : .clear))
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }

    private func actionButton(_ symbol: String, hovered: Binding<Bool>, hoverColor: SwiftUI.Color, hoverFill: Double,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbol == "xmark" ? 11 : 11.5, weight: .medium))
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(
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
    /// A proxy account with no proxy bound cannot start: the page asks for the proxy instead.
    static let pendingTitle = "待绑定代理"
    static let bindTitle = "绑定代理"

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
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(titleColor)
            if pending {
                Button(StoppedPage.bindTitle) { model.sheet = .replaceNode(rt) }
                    .buttonStyle(.ccPrimary)
                    .gated(.network, by: rt.overview)
            } else {
                Button("启动") { model.powerToggle(rt) }
                    .buttonStyle(.ccPrimary)
                    .disabled(rt.lifecycleRefusal != nil)
                    .help(rt.lifecycleRefusal ?? "")
            }
        }
    }
}

struct BrowserView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        ZStack(alignment: .bottom) {
            if rt.vmState == .stopped {
                Image(systemName: "power.circle")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(Palette.ink3)
                    .accessibilityHidden(true)
                    .stoppedPageAction(rt, model: model, titleColor: Palette.ink)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.canvas)
            } else if case .app = rt.desktopAppProjection.focus {
                BootOverlay(text: "正在准备…")
            } else {
                GuestDisplayRepresentable(rt: rt)
            }
            if model.imeVisible, !rt.showsDisconnect, rt.vmState == .running { IMEBar().padding(.bottom, 70) }
            if rt.showsDisconnect {
                Text(AccountPhase.pausedDisconnected.label).font(.system(size: 15.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.ultraThinMaterial.opacity(0.6))
                .background(SwiftUI.Color(red: 20 / 255, green: 22 / 255, blue: 27 / 255).opacity(0.78))
                .allowsHitTesting(true)
            }
        }
        .background(Palette.canvas)
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.clipboardPaused.contains(rt.id), rt.clipboardSyncEnabled, !rt.showsDisconnect {
                HStack(spacing: 6) {
                    Image(systemName: "hand.tap")
                    Text("点击页面后可粘贴")
                    Spacer()
                }
                .font(.system(size: 12))
                .foregroundStyle(Palette.amber)
                .padding(.horizontal, 22).padding(.vertical, 6)
                .background(Palette.amberSoft)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            // The pill sits above the ZStack, so it must go away with the 已暂停联网 scrim (UX-1):
            // nothing on the paused page may stay clickable except the banner's 重试 / 更换.
            // Placed at bottom-trailing (14pt inset) to stay clear of Chromium's top tab bar & window buttons.
            if BrowserChrome.showsControls(vmRunning: rt.vmState == .running, disconnected: rt.showsDisconnect) {
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(get: { rt.clipboardSyncEnabled }, set: { rt.setClipboardSync($0) })) {
                        Text("剪贴板同步")
                            .font(.system(size: 11.5))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .disabled(rt.legacyClipboardDisabled)
                    .toggleStyle(.checkbox).controlSize(.mini)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("自动同步纯文本；外部终端按 Ctrl-V 粘贴图片需单独确认")
                    Button { model.toggleIME() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "keyboard").font(.system(size: 11))
                            Text("中文输入").fixedSize(horizontal: true, vertical: false)
                        }
                        .font(.system(size: 11.5))
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.ccLink)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("页面内可直接输入中文；⌘⇧I 可打开独立输入条")
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .modifier(BrowserControlsPillModifier())
                .padding(.bottom, 14).padding(.trailing, 14)
            }
        }
    }
}

/// What the browser page shows on top of the guest display.
enum BrowserChrome {
    /// 剪贴板同步 / 中文输入 pill: only on a running VM whose page is not under the disconnect scrim.
    static func showsControls(vmRunning: Bool, disconnected: Bool) -> Bool { vmRunning && !disconnected }
}

private struct BrowserControlsPillModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: .capsule)
        } else {
            content
                .background(Capsule().fill(.regularMaterial))
                .overlay(Capsule().strokeBorder(Palette.hairline2, lineWidth: 0.5))
                .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.10), radius: 8, x: 0, y: 2)
        }
    }
}

struct GuestDisplayRepresentable: NSViewRepresentable {
    @ObservedObject var rt: AccountRuntime

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) { attach(to: container) }

    private func attach(to container: NSView) {
        let v = rt.displayView()
        guard v.superview !== container else { return }
        v.removeFromSuperview()
        v.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: container.leadingAnchor), v.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            v.topAnchor.constraint(equalTo: container.topAnchor), v.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        DispatchQueue.main.async { v.window?.makeFirstResponder(v) }
    }
}

/// Native text field so the macOS IME works; Enter (after composition) sends `paste_text`.
struct IMEBar: View {
    @EnvironmentObject var model: AppModel
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            TextField("", text: $text, prompt: Text("输入后回车").foregroundStyle(Palette.ink3))
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Palette.cardSurface))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.hairline2, lineWidth: 0.5))
                .focused($focused)
                .onSubmit {
                    let t = text.trimmingCharacters(in: .newlines)
                    text = ""
                    if t.isEmpty { model.closeIME() } else { model.sendIME(t) }
                }
                .onExitCommand { model.closeIME() }
            Button { model.closeIME() } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(IconButtonStyle())
            .help("关闭 (Esc)")
            .accessibilityLabel("关闭输入条")
        }
        .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 10)
        .frame(width: 480)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Palette.accent, lineWidth: 1))
        .shadow(color: Color(red: 15 / 255, green: 29 / 255, blue: 56 / 255).opacity(0.24), radius: 22, x: 0, y: 12)
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
}

// MARK: 终端

/// What a first `claude` run asks for (Issue #11). Frozen (docs/ux/README.md §4): not shown above the
/// terminal nor on the 新建账号 ready page — Claude Code's own screen asks for the theme and the login.
enum ClaudeLoginGuide {
    static let firstRun = "首次运行 Claude Code 时，在终端按回车接受默认主题，再选择已有的 Claude 订阅账号登录，等待内置浏览器自动打开即可。"
}

struct TerminalTabView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        if rt.vmState == .stopped {
            stopped
        } else {
            terminal
        }
    }

    /// Mirrors the browser's 已关机 page, on the terminal's dark canvas.
    private var stopped: some View {
        Image(systemName: "terminal")
            .font(.system(size: 30, weight: .light))
            .foregroundStyle(Color.white.opacity(0.45))
            .accessibilityHidden(true)
            .stoppedPageAction(rt, model: model, titleColor: Color(hex: 0xE5E7EB))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: 0x13161D))
    }

    private var terminal: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                TerminalDirectoryMenu(rt: rt, terminal: rt.terminal)
                Spacer()
                if rt.externalSessions > 0 {
                    Text("+\(rt.externalSessions) 外部会话")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(hex: 0x9CA3AF))
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 38)
            .background(Color(hex: 0x191D26))
            .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.07)).frame(height: 0.5) }
            .environment(\.colorScheme, .dark)
            TerminalRepresentable(session: rt.terminal)
                .padding(.horizontal, 18).padding(.vertical, 14)
                .background(Color(hex: 0x13161D))
        }
        .onAppear {
            if rt.vmState == .running { rt.terminal.ensureOpen(cwd: rt.terminal.cwd ?? AppModel.defaultTerminalCwd(rt.config, isSamePathMounted: rt.isSamePathMounted)) }
        }
        .onChange(of: rt.vmState) { _, s in
            if s == .running { rt.terminal.ensureOpen(cwd: rt.terminal.cwd ?? AppModel.defaultTerminalCwd(rt.config, isSamePathMounted: rt.isSamePathMounted)) }
        }
    }
}

/// Dark ghost capsule dropdown replacing the stock blue macOS NSPopUpButton.
/// Uses a plain Button + Popover so SwiftUI never flattens the capsule fill, stroke, or chevron.
private struct TerminalDirectoryMenu: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    @ObservedObject var terminal: TerminalSession
    @State private var open = false
    @State private var hovered = false

    private var currentPath: String { terminal.cwd ?? "~" }
    private var displayLabel: String {
        if currentPath == "~" { return "~" }
        return FolderPolicy.guestDisplay(currentPath)
    }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.60))
                Text(displayLabel)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color(hex: 0xE5E7EB))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(displayLabel)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.55))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color.white.opacity(hovered || open ? 0.12 : 0.07))
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(hovered || open ? 0.22 : 0.12), lineWidth: 0.75)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            // Design order: ~/share/<alias> entries, separator, ~（客机家目录）.
            VStack(alignment: .leading, spacing: 2) {
                if !rt.config.sharedFolders.isEmpty {
                    TerminalDirRow(label: FolderPolicy.guestDisplay(rt.config.shareRoot), selected: currentPath == rt.config.shareRoot) {
                        open = false
                        terminal.changeDirectory(rt.config.shareRoot)
                    }
                    // Mac folder name first (aliases like ~/share/----- are hard to tell apart), guest path below.
                    ForEach(model.terminalProjects(in: rt)) { project in
                        TerminalDirRow(label: project.name, detail: FolderPolicy.guestDisplay(project.path),
                                       status: project.unavailable?.label, selected: currentPath == project.path) {
                            open = false
                            model.openTerminalProject(project.folder, in: rt)
                        }
                        .disabled(project.unavailable != nil)
                        .help(project.unavailable?.detail ?? FolderPolicy.display(project.folder.hostPath))
                    }
                    Rectangle().fill(Color.white.opacity(0.10)).frame(height: 0.5).padding(.horizontal, 8).padding(.vertical, 3)
                }
                TerminalDirRow(label: "~", selected: currentPath == "~") {
                    open = false
                    terminal.changeDirectory("~")
                }
            }
            .padding(5)
            .frame(minWidth: 200)
            .environment(\.colorScheme, .dark)
        }
    }
}

private struct TerminalDirRow: View {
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
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 12)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .font(.system(size: 12, design: detail == nil ? .monospaced : .default))
                        .foregroundStyle(Color(hex: 0xE5E7EB))
                    if let detail {
                        Text(detail)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Color(hex: 0x9CA3AF))
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .opacity(enabled ? 1 : 0.45)
                Spacer(minLength: 8)
                if let status {
                    Text(status).font(.system(size: 11)).foregroundStyle(Palette.amber).fixedSize()
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovered && enabled ? Color.white.opacity(0.10) : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

struct TerminalRepresentable: NSViewRepresentable {
    let session: TerminalSession

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        updateNSView(container, context: context)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        let v = session.view
        // Align SwiftTerm canvas exactly with #13161D container background (no seam).
        v.nativeBackgroundColor = NSColor(srgbRed: 0x13 / 255.0, green: 0x16 / 255.0, blue: 0x1D / 255.0, alpha: 1)
        v.nativeForegroundColor = NSColor(srgbRed: 0xE5 / 255.0, green: 0xE7 / 255.0, blue: 0xEB / 255.0, alpha: 1)
        if v.font.pointSize != 12.5 {
            v.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        }
        guard v.superview !== container else { return }
        v.removeFromSuperview()
        v.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: container.leadingAnchor), v.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            v.topAnchor.constraint(equalTo: container.topAnchor), v.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        DispatchQueue.main.async { v.window?.makeFirstResponder(v) }
    }
}

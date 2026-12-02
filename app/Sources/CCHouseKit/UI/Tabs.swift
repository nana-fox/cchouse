import AppKit
import CCHCore
import SwiftTerm
import SwiftUI

// MARK: 概览

struct OverviewView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if model.baseAvailable, !model.claudeCache.isInstalled {
                    ClaudeCodeBanner(cache: model.claudeCache)
                }
                if model.baseUpdateAvailable, rt.upgrading == nil {
                    UpgradeBanner(text: "有新版运行环境可下载。更新后，各账号可一键升级并保留 Claude Code 登录态。",
                                  working: model.baseSetup.isWorking, button: "下载更新") { model.updateBase() }
                }
                if let phase = rt.upgrading {
                    UpgradeBanner(text: UpgradeBanner.label(phase), working: true) {}
                } else if model.upgradeAvailable(rt) {
                    UpgradeBanner(text: "这个账号可以换用新版运行环境：Claude Code 登录态、网络与项目文件夹都会保留（内置浏览器需重新登录）。", working: false) {
                        model.dialog = .upgrade(rt)
                    }
                }
                ClaudeCard(rt: rt)
                NodeCard(rt: rt)
                FoldersCard(rt: rt)
            }
            .frame(maxWidth: 660)
            .padding(.horizontal, 32).padding(.top, 24).padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .background(Palette.canvas)
        .onAppear { rt.refreshClaudeStatus() }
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
                if case .working(_, _, let fraction?) = cache.state { WizardProgressBar(value: fraction) }
            }
            Spacer(minLength: 8)
            if cache.isWorking {
                Button("取消") { model.cancelClaudeCode() }.buttonStyle(.cc)
            } else {
                Button(failed ? "重试" : "下载 Claude Code") { model.downloadClaudeCode() }.buttonStyle(.ccPrimary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(hex: 0xEEF5FF)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.accent.opacity(0.22), lineWidth: 0.5))
    }

    private var failed: Bool { if case .failed = cache.state { return true }; return false }
    private var icon: String { cache.isWorking ? "arrow.down.circle" : (failed ? "exclamationmark.triangle" : "terminal") }

    private var text: String {
        switch cache.state {
        case .working(let title, let detail, _): return detail.map { "\(title) · \($0)" } ?? title
        case .failed(let msg, _): return "Claude Code 下载失败：\(msg)"
        case .idle: return "还没有下载 Claude Code。用本机网络下载一次（\(ClaudeCodeText.size)），所有账号共用，不消耗节点流量。"
        }
    }
}

/// 概览 top banner: 「升级环境（保留登录态）」 offer, or its progress.
struct UpgradeBanner: View {
    var text: String
    var working: Bool
    var button = "升级环境（保留 Claude Code 登录态）"
    var action: () -> Void

    static func label(_ p: UpgradeMigration.Phase) -> String {
        switch p {
        case .backingUp: return "正在升级环境：备份 Claude Code 登录态…"
        case .cloning: return "正在升级环境：换用新版运行环境…"
        case .restoring: return "正在升级环境：恢复并校验 Claude Code 登录态…"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: working ? "arrow.triangle.2.circlepath" : "sparkles").font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Palette.accent)
            Text(text).font(.system(size: 12.5)).foregroundStyle(Palette.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if working {
                ProgressView().controlSize(.small)
            } else {
                Button(button, action: action).buttonStyle(.ccPrimary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(hex: 0xEEF5FF)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.accent.opacity(0.22), lineWidth: 0.5))
    }
}

struct Card<Content: View, Actions: View>: View {
    var label: String
    @ViewBuilder var actions: Actions
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.ink3)
                Spacer()
                actions
            }
            .frame(minHeight: 22)
            .padding(.bottom, 12)
            content
        }
        .padding(.horizontal, 20).padding(.vertical, 18)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white)
                .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.03), radius: 1.5, x: 0, y: 1)
                .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.055), radius: 10, x: 0, y: 4)
        )
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.5))
    }
}

struct ClaudeCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        let s = rt.claude
        Card(label: "Claude 账号") {
            if let plan = s?.plan, s?.loggedIn == true {
                Text(plan).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Palette.ink)
                    .padding(.horizontal, 9).frame(height: 22)
                    .background(Capsule().fill(Palette.planBadge))
            }
        } content: {
            if let s, s.loggedIn {
                HStack(alignment: .firstTextBaseline) {
                    Text(s.email ?? "已登录").font(.system(size: 16, weight: .semibold)).tracking(-0.2).lineLimit(1)
                    Spacer()
                    Text(Fmt.relative(s.fetchedAt) == "刚刚" ? "刚刚更新" : Fmt.relative(s.fetchedAt))
                        .font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
                }
                if s.rate5hPct == nil && s.rate7dPct == nil {
                    // Usage is reported by Claude Code itself: nothing to show until it has run once.
                    Text("运行一次 Claude Code 后显示额度").font(.system(size: 12.5)).foregroundStyle(Palette.ink3)
                        .padding(.top, 12)
                } else {
                    HStack(spacing: 20) {
                        QuotaBar(name: "5 小时额度", pct: s.rate5hPct, reset: s.rate5hReset)
                        QuotaBar(name: "7 天额度", pct: s.rate7dPct, reset: s.rate7dReset)
                    }
                    .padding(.top, 16)
                }
            } else if rt.mode == .offline {
                // No outside connection: logging in needs a network first.
                HStack {
                    Text("联网后即可登录 Claude").font(.system(size: 13)).foregroundStyle(Palette.ink2)
                    Spacer()
                    Button("配置网络") { model.sheet = .replaceNode(rt) }.buttonStyle(.cc)
                }
            } else {
                HStack {
                    Text(rt.vmState == .running ? (s == nil ? (rt.claudeStatusError ?? "正在读取登录状态…") : "尚未登录 Claude Code") : "开机后显示登录状态与额度")
                        .font(.system(size: 13.5)).foregroundStyle(Palette.ink2)
                    Spacer()
                    if s?.loggedIn == false || rt.vmState == .stopped {
                        // `claude` in the terminal starts the OAuth loop: link → this account's browser → back here.
                        Button("在终端中登录") { model.loginInTerminal(rt) }.buttonStyle(.ccPrimary)
                    }
                }
            }
        }
    }
}

struct QuotaBar: View {
    var name: String
    var pct: Double?
    var reset: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(name).foregroundStyle(Palette.ink2).font(.system(size: 12, weight: .medium))
                    Text(pct.map { "\(Int($0.rounded()))%" } ?? "—")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Palette.ink)
                }
                Spacer(minLength: 8)
                Text(Fmt.resetLabel(reset) ?? "").font(.system(size: 11)).foregroundStyle(Palette.ink3).lineLimit(1)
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

    var body: some View {
        switch rt.mode {
        case .offline: offlineCard
        case .hostDirect: hostDirectCard
        case .fixedNode: fixedCard
        }
    }

    /// `.offline-empty`: no network yet (accounts created offline by earlier versions).
    private var offlineCard: some View {
        Card(label: "网络") {
            Text("未联网").font(.system(size: 12)).foregroundStyle(Palette.ink3)
        } content: {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("尚未配置网络").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.ink)
                    Text("这个账号环境当前不联网。可先用你的 Mac 的网络，或绑定固定节点（出口 IP 固定、零直连）。")
                        .font(.system(size: 13)).foregroundStyle(Palette.ink2).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button("配置网络") { model.sheet = .replaceNode(rt) }.buttonStyle(.ccPrimary).fixedSize()
            }
        }
    }

    /// 本机网络 (VZNAT): a neutral state, with 绑定固定节点 one click away.
    private var hostDirectCard: some View {
        Card(label: "网络") {
            Button("绑定固定节点") { model.sheet = .replaceNode(rt) }.buttonStyle(.cc)
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                Text("本机网络")
                    .font(.system(size: 18, weight: .semibold)).tracking(-0.27)
                    .foregroundStyle(rt.phase == .stopped ? Palette.ink3 : Palette.ink)
                Text("和你的 Mac 用同一个网络出口。绑定固定节点后出口 IP 固定，且断网时不会回落到本机网络。")
                    .font(.system(size: 13)).foregroundStyle(Palette.ink2)
            }
        }
    }

    private var fixedCard: some View {
        let probe = rt.config.lastProbe
        return Card(label: "网络") {
            HStack(spacing: 8) {
                Text(probe.map { Fmt.relative($0.checkedAt) } ?? "未检测").font(.system(size: 12)).foregroundStyle(Palette.ink3)
                if rt.phase == .online {
                    Button(rt.checking ? "检测中…" : "检测") {
                        rt.recheck { err in model.showToast(err ?? "检测正常") }
                    }
                    .buttonStyle(.ccGhost).disabled(rt.checking)
                }
                Button("更换") { model.sheet = .replaceNode(rt) }.buttonStyle(.cc)
            }
        } content: {
            let detailTooltip = [rt.config.proxy?.endpointLabel, probe.map { "\($0.latencyMs)ms" }]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            VStack(alignment: .leading, spacing: 6) {
                Text(rt.showsDisconnect ? "已暂停联网" : (probe?.ip ?? "—"))
                    .font(.system(size: 24, weight: .semibold, design: .monospaced)).tracking(-0.6)
                    .foregroundStyle(rt.phase == .stopped ? Palette.ink3 : Palette.ink)
                Text([rt.city, probe?.isp, rt.isTwoHop ? "两跳" : "单节点"]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 13)).foregroundStyle(Palette.ink2)
            }
            .help(detailTooltip)
        }
    }
}

struct FoldersCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        Card(label: "项目文件夹") {
            Button { model.pickFolder(for: rt) } label: {
                HStack(spacing: 4) { Image(systemName: "plus").font(.system(size: 11, weight: .medium)); Text("添加") }
            }
            .buttonStyle(.ccGhost)
        } content: {
            if rt.config.sharedFolders.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 13.5))
                        .foregroundStyle(Palette.ink3)
                    Text("尚未添加项目文件夹，点击右上角「添加」建立 Mac 与账号环境的目录映射。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Palette.ink3)
                }
                .padding(.vertical, 2)
            } else {
                VStack(spacing: 2) {
                    ForEach(rt.config.sharedFolders) { f in FolderRow(folder: f, rt: rt) }
                }
                .padding(.horizontal, -10)
            }
        }
    }
}

/// `.folder-row`: Mac path → ~/share/<alias>, copy-guest-path button, hover-only remove (撤销 in toast).
struct FolderRow: View {
    @EnvironmentObject var model: AppModel
    var folder: AccountConfig.SharedFolder
    @ObservedObject var rt: AccountRuntime
    @State private var hover = false
    @State private var copyHover = false
    @State private var delHover = false

    private var guestPath: String { FolderPolicy.guestDisplay(folder.guestMount) }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 9) {
                FolderIcon()
                Text(FolderPolicy.display(folder.hostPath))
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1).truncationMode(.middle)
                    .help(folder.hostPath)
                Image(systemName: "arrow.right")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Palette.ink3)
                Text(guestPath)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Palette.ink2)
                    .lineLimit(1)
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(hex: 0xF1F5F9)))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.06), lineWidth: 0.5))
                    .fixedSize()
                if !FileManager.default.fileExists(atPath: folder.hostPath) {
                    Text("已不存在").font(.system(size: 11)).foregroundStyle(Palette.amber).fixedSize()
                } else if let issue = rt.folderIssues[folder.id] {
                    Text("需重新授权").font(.system(size: 11)).foregroundStyle(Palette.red).help(issue).fixedSize()
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 2) {
                actionButton("doc.on.doc", hovered: $copyHover, hoverColor: Palette.ink, hoverFill: 0.06) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(guestPath, forType: .string)
                    model.showToast("已复制 \(guestPath)")
                }
                .help("复制账号环境路径 \(guestPath)")
                actionButton("xmark", hovered: $delHover, hoverColor: Palette.red, hoverFill: 0, redFill: true) {
                    model.removeFolder(folder, from: rt)
                }
                .opacity(hover ? 1 : 0)
                .help("移除")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8.5)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(hover ? 0.035 : 0)))
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }

    private func actionButton(_ symbol: String, hovered: Binding<Bool>, hoverColor: SwiftUI.Color, hoverFill: Double,
                              redFill: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbol == "xmark" ? 10.5 : 11, weight: .medium))
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(
                    hovered.wrappedValue ? (redFill ? Palette.red.opacity(0.08) : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(hoverFill)) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(hovered.wrappedValue ? hoverColor : Palette.ink3)
        .onHover { hovered.wrappedValue = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered.wrappedValue)
    }
}

// MARK: 浏览器

struct BrowserView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        ZStack(alignment: .bottom) {
            if rt.vmState == .stopped {
                VStack(spacing: 14) {
                    Image(systemName: "power.circle")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(Palette.ink3)
                    VStack(spacing: 4) {
                        Text("\(rt.config.displayName) 已关机")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Palette.ink)
                        Text("启动后将自动打开独立浏览器环境。")
                            .font(.system(size: 13))
                            .foregroundStyle(Palette.ink2)
                    }
                    Button("启动并打开浏览器") { model.powerToggle(rt) }
                        .buttonStyle(.ccPrimary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(hex: 0xFAF9F6))
            } else {
                GuestDisplayRepresentable(rt: rt)
            }
            if model.imeVisible, !rt.showsDisconnect, rt.vmState == .running { IMEBar().padding(.bottom, 70) }
            if rt.showsDisconnect {
                VStack(spacing: 6) {
                    Text("节点已断开，\(rt.config.displayName) 已暂停联网").font(.system(size: 15.5, weight: .semibold))
                    Text("点击顶部「重试」或「更换」继续。").font(.system(size: 13)).foregroundStyle(.white.opacity(0.72))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.ultraThinMaterial.opacity(0.6))
                .background(SwiftUI.Color(red: 20 / 255, green: 22 / 255, blue: 27 / 255).opacity(0.78))
                .allowsHitTesting(true)
            }
        }
        .background(Color(hex: 0xFAF9F6))
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.clipboardPaused.contains(rt.id), rt.clipboardSyncEnabled, !rt.showsDisconnect {
                HStack(spacing: 6) {
                    Image(systemName: "hand.tap")
                    Text("剪贴板同步已暂停（页面是自动打开的）：点击页面后可粘贴")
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
                    .help("仅在本窗口前台显示该账号时同步纯文本，单次上限 1 MiB")
                    Button { model.toggleIME() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "keyboard").font(.system(size: 11))
                            Text("中文输入").fixedSize(horizontal: true, vertical: false)
                        }
                        .font(.system(size: 11.5))
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.ccGhost)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("中文输入（⌘⇧I）")
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(Capsule().fill(.regularMaterial))
                .overlay(Capsule().strokeBorder(Palette.hairline2, lineWidth: 0.5))
                .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.10), radius: 8, x: 0, y: 2)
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
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("用 Mac 输入法输入，回车填入")
                Spacer()
                Button("ESC") { model.imeVisible = false }.buttonStyle(.plain).foregroundStyle(Palette.ink3)
                    .keyboardShortcut(.cancelAction)
            }
            .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Palette.accent)
            TextField("输入中文，按回车发送…", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.hairline2, lineWidth: 0.5))
                .focused($focused)
                .onSubmit {
                    let t = text.trimmingCharacters(in: .newlines)
                    text = ""
                    model.sendIME(t)
                }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(width: 480)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(.regularMaterial)
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.88)))
        )
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Palette.accent, lineWidth: 1))
        .shadow(color: Color(red: 15 / 255, green: 29 / 255, blue: 56 / 255).opacity(0.24), radius: 22, x: 0, y: 12)
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
}

// MARK: 终端

/// What a first `claude` run asks for (Issue #11), shown on the 新建账号 ready page and above the terminal.
enum ClaudeLoginGuide {
    static let firstRun = "首次运行 Claude Code 时，在终端按回车接受默认主题，再选择已有的 Claude 订阅账号登录，等待内置浏览器自动打开即可。"

    /// Above the terminal only once the account is known not to be logged in.
    static func showsInTerminal(loggedIn: Bool?) -> Bool { loggedIn == false }
}

/// The hint above the terminal follows the account's next real step (Issue #26):
/// download Claude Code → connect the network → the first-run login steps.
enum TerminalGuide: Equatable {
    case downloadClaudeCode(offline: Bool)
    case connectNetwork
    case login

    /// Nothing once logged in or while the status is unknown (ClaudeLoginGuide.showsInTerminal).
    static func current(claudeInstalled: Bool, mode: NetworkMode, loggedIn: Bool?) -> TerminalGuide? {
        guard ClaudeLoginGuide.showsInTerminal(loggedIn: loggedIn) else { return nil }
        if !claudeInstalled { return .downloadClaudeCode(offline: mode == .offline) }
        return mode == .offline ? .connectNetwork : .login
    }

    var message: String {
        switch self {
        case .downloadClaudeCode(let offline):
            let download = "还没有下载 Claude Code：点右侧「下载 Claude Code」，或在「偏好设置 → Claude Code」点「下载」。"
            return offline ? download + "当前账号未联网，下载后还需配置网络、联网后才能登录授权 Claude Code。"
                           : download + "下载完成后，在终端运行 claude 登录。"
        case .connectNetwork:
            return "当前账号未联网：点右侧「配置网络」并联网后，才能在终端运行 claude 登录授权 Claude Code。"
        case .login:
            return ClaudeLoginGuide.firstRun
        }
    }

    /// Fixed-title button on the right; the download button follows the cache state (downloadAction).
    var actionTitle: String? { self == .connectNetwork ? "配置网络" : nil }

    enum DownloadAction: Equatable {
        case download
        case cancel(progress: Double?)
        case retry

        var title: String {
            switch self {
            case .download: return "下载 Claude Code"
            case .cancel: return "取消"
            case .retry: return "重试"
            }
        }
    }

    static func downloadAction(_ state: ClaudeCache.State) -> DownloadAction {
        switch state {
        case .idle: return .download
        case .working(_, _, let fraction): return .cancel(progress: fraction)
        case .failed: return .retry
        }
    }

    /// Progress / failure line under the download hint.
    static func downloadStatus(_ state: ClaudeCache.State) -> String? {
        switch state {
        case .idle: return nil
        case .working(let title, let detail, _): return detail.map { "\(title) · \($0)" } ?? title
        case .failed(let msg, _): return "Claude Code 下载失败：\(msg)"
        }
    }
}

struct TerminalTabView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Text("目录")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(hex: 0x9CA3AF))
                    TerminalDirectoryMenu(rt: rt)
                }
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(rt.terminal.isLive ? Color(hex: 0x4ADE80) : Color(hex: 0x6B7280))
                        .frame(width: 5.5, height: 5.5)
                    Text(rt.externalSessions > 0 ? "另有 \(rt.externalSessions) 个外部终端已连接" : "内置终端")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(hex: 0x9CA3AF))
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 38)
            .background(Color(hex: 0x191D26))
            .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.07)).frame(height: 0.5) }
            .environment(\.colorScheme, .dark)
            if let guide = TerminalGuide.current(claudeInstalled: model.claudeCache.isInstalled, mode: rt.mode, loggedIn: rt.claude?.loggedIn) {
                TerminalGuideBar(guide: guide, cache: model.claudeCache) { model.sheet = .replaceNode(rt) }
            }
            TerminalRepresentable(session: rt.terminal)
                .padding(.horizontal, 18).padding(.vertical, 14)
                .background(Color(hex: 0x13161D))
        }
        .onAppear {
            if rt.vmState == .running { rt.terminal.ensureOpen(cwd: rt.terminal.cwd ?? AppModel.defaultTerminalCwd(rt.config)) }
        }
        .onChange(of: rt.vmState) { _, s in
            if s == .running { rt.terminal.ensureOpen(cwd: rt.terminal.cwd ?? AppModel.defaultTerminalCwd(rt.config)) }
        }
    }
}

/// Dark strip between the terminal header and the terminal: the TerminalGuide text plus its action.
private struct TerminalGuideBar: View {
    @EnvironmentObject var model: AppModel
    let guide: TerminalGuide
    @ObservedObject var cache: ClaudeCache
    let configureNetwork: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: icon).font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(failed ? Color(hex: 0xFCA5A5) : Color(hex: 0x93C5FD))
            VStack(alignment: .leading, spacing: 5) {
                Text(guide == .login ? ClaudeLoginGuide.firstRun : guide.message)
                    .foregroundStyle(Color(hex: 0xBFDBFE))
                    .fixedSize(horizontal: false, vertical: true)
                if case .downloadClaudeCode = guide, let status = TerminalGuide.downloadStatus(cache.state) {
                    Text(status)
                        .font(.system(size: 11.5))
                        .foregroundStyle(failed ? Color(hex: 0xFCA5A5) : Color(hex: 0x9CA3AF))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if case .downloadClaudeCode = guide, case .cancel(let progress?) = TerminalGuide.downloadAction(cache.state) {
                    ProgressView(value: progress).progressViewStyle(.linear).tint(Color(hex: 0x60A5FA)).frame(maxWidth: 320)
                }
            }
            Spacer(minLength: 8)
            action
        }
        .font(.system(size: 12))
        .padding(.horizontal, 18).padding(.vertical, 8)
        .background(Color(hex: 0x172036))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.07)).frame(height: 0.5) }
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var action: some View {
        switch guide {
        case .downloadClaudeCode:
            let a = TerminalGuide.downloadAction(cache.state)
            switch a {
            case .cancel: Button(a.title) { model.cancelClaudeCode() }.buttonStyle(.cc).fixedSize()
            case .download, .retry: Button(a.title) { model.downloadClaudeCode() }.buttonStyle(.ccPrimary).fixedSize()
            }
        case .connectNetwork:
            Button(guide.actionTitle ?? "配置网络") { configureNetwork() }.buttonStyle(.ccPrimary).fixedSize()
        case .login:
            EmptyView()
        }
    }

    private var failed: Bool { if case .failed = cache.state, case .downloadClaudeCode = guide { return true }; return false }
    private var icon: String {
        switch guide {
        case .downloadClaudeCode: return failed ? "exclamationmark.triangle" : "arrow.down.circle"
        case .connectNetwork: return "network.slash"
        case .login: return "info.circle"
        }
    }
}

/// Dark ghost capsule dropdown replacing the stock blue macOS NSPopUpButton.
/// Uses a plain Button + Popover so SwiftUI never flattens the capsule fill, stroke, or chevron.
private struct TerminalDirectoryMenu: View {
    @ObservedObject var rt: AccountRuntime
    @State private var open = false
    @State private var hovered = false

    private var currentPath: String { rt.terminal.cwd ?? "~" }
    private var displayLabel: String {
        if currentPath == "~" { return "~（账号环境的家目录）" }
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
                    .fixedSize(horizontal: true, vertical: false)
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
                        rt.terminal.changeDirectory(rt.config.shareRoot)
                    }
                    ForEach(rt.config.sharedFolders) { f in
                        TerminalDirRow(label: FolderPolicy.guestDisplay(f.guestMount), selected: currentPath == f.guestMount) {
                            open = false
                            rt.terminal.changeDirectory(f.guestMount)
                        }
                    }
                    Rectangle().fill(Color.white.opacity(0.10)).frame(height: 0.5).padding(.horizontal, 8).padding(.vertical, 3)
                }
                TerminalDirRow(label: "~（账号环境的家目录）", selected: currentPath == "~") {
                    open = false
                    rt.terminal.changeDirectory("~")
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
    var selected: Bool
    var action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 12)
                Text(label)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color(hex: 0xE5E7EB))
                    .lineLimit(1)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovered ? Color.white.opacity(0.10) : .clear)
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

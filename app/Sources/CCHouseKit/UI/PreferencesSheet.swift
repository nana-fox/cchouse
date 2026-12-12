import AppKit
import CCHCore
import SwiftUI

struct PreferencesSheet: View {
    @EnvironmentObject var model: AppModel
    /// Observed directly: a download started on the first screen keeps changing it while this sheet is open.
    @ObservedObject var setup: BaseSetup
    /// Same for the shared Claude Code download (started on the setup page or the 概览 banner).
    @ObservedObject var claudeCache: ClaudeCache
    var previewUpdate: UpdateChecker.State? = nil
    /// Offscreen snapshots pin the machine-dependent rows.
    var previewCLIStatus: CLIInstaller.Status? = nil
    var previewUsage: MaintenanceCenter.DiskReport? = nil

    var body: some View {
        CCSheet("偏好设置", bodySpacing: 12, onClose: { model.sheet = nil }) {
            CCGroupBox {
                TierPreferenceRow(selection: Binding(get: { model.global.defaultTier }, set: { model.setTier($0) }))
                    .padding(.horizontal, 12).padding(.vertical, 10)
            }
            CCGroupBox { AppearancePreferenceRows() }
            CCGroupBox {
                if !model.baseNeedsSetup {
                    claudeRow
                    CCGroupDivider()
                }
                cliRow
                if let error = model.cliError {
                    NoteBox(tone: .red, text: error).padding(.horizontal, 12).padding(.bottom, 10)
                }
                CCGroupDivider()
                updateRow
            }
            CCGroupBox { usageRow }
        } footer: {
            Spacer()
            Button("完成") { model.sheet = nil }.buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)
        }
        .onAppear { model.refreshDiskUsage() }
    }

    private var usage: MaintenanceCenter.DiskReport? { previewUsage ?? model.maintenance.usage }

    static let width: CGFloat = SheetLayout.standardWidth
    static let horizontalPadding: CGFloat = SheetLayout.horizontalPadding

    static let appUpdateTitle = "cchouse"

    /// The cchouse update row's subtitle for each state.
    static func updateSubtitle(_ state: UpdateChecker.State, current: String) -> String {
        switch state {
        case .available(let v, _): return "新版本 \(v)"
        case .checking: return "正在检查…"
        case .upToDate: return "\(current) · 已是最新"
        case .rateLimited(_, let seconds):
            guard let seconds, seconds > 0 else { return "暂时无法检查更新，请稍后重试" }
            let wait = seconds < 60 ? "\(seconds) 秒" : "\((seconds - 1) / 60 + 1) 分钟"
            return "请求过于频繁，请约 \(wait)后再试"
        case .failed(let msg): return msg
        case .idle: return "当前版本 \(current)"
        }
    }

    /// 偏好设置 → Claude Code, the line under the title.
    static func claudeSubtitle(_ state: ClaudeCache.State, installed: String?) -> String {
        switch state {
        case .working(let title, let detail, _): return detail.map { "\(title) · \($0)" } ?? title
        case .failed(let msg, _): return msg
        case .idle: return installed.map { "当前版本 \($0)" } ?? "未下载"
        }
    }

    @ViewBuilder private var claudeRow: some View {
        let failed: Bool = { if case .failed = claudeCache.state { return true }; return false }()
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Claude Code").font(.cc(.body, weight: .medium)).foregroundStyle(Palette.ink)
                Text(setup.isWorking && !claudeCache.isWorking ? "正在准备…" : Self.claudeSubtitle(claudeCache.state, installed: claudeCache.installedVersion))
                    .font(.cc(.footnote))
                    .foregroundStyle(failed ? Palette.red : Palette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                if case .working(_, _, let fraction?) = claudeCache.state {
                    WizardProgressBar(value: fraction).padding(.top, 4)
                }
            }
            Spacer(minLength: 12)
            if claudeCache.isWorking {
                Button("取消") { model.cancelClaudeCode() }.buttonStyle(.cc)
            } else if claudeCache.isInstalled {
                Button("检查更新") { model.downloadClaudeCode() }.buttonStyle(.cc).disabled(setup.isWorking)
            } else {
                Button(failed ? "重试" : "下载") { model.downloadClaudeCode() }.buttonStyle(.cc)
                    .help(ClaudeCodeText.size).disabled(setup.isWorking)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    @ViewBuilder private var updateRow: some View {
        let state = previewUpdate ?? model.maintenance.update
        CCSettingsRow(title: Self.appUpdateTitle, subtitle: Self.updateSubtitle(state, current: MaintenanceCenter.appVersion)) {
            switch state {
            case .available(_, let page):
                Button("下载") { model.maintenance.openReleasePage(page) }.buttonStyle(.cc)
            case .checking:
                ProgressView().controlSize(.small)
            case .upToDate, .idle:
                Button("检查更新") { model.maintenance.checkForUpdates() }.buttonStyle(.cc)
            case .rateLimited(let page, _):
                Button("前往下载页") { model.maintenance.openReleasePage(page) }.buttonStyle(.cc)
            case .failed:
                Button("重试") { model.maintenance.checkForUpdates() }.buttonStyle(.cc)
            }
        }
    }

    private var usageRow: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("磁盘占用").font(.cc(.body, weight: .medium)).foregroundStyle(Palette.ink)
            Text(usage.map { "共 \(DiskUsage.format($0.total))" } ?? "正在计算…")
                .font(.cc(.footnote)).foregroundStyle(Palette.ink3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    @ViewBuilder private var cliRow: some View {
        switch previewCLIStatus ?? model.cliStatus {
        case .unavailable:
            CCSettingsRow(title: "终端命令 cch", subtitle: "仅在 cchouse.app 中可安装") {
                HStack(spacing: 5) { StatusDot(color: Palette.grayDot); Text("不可用") }
                    .font(.cc(.footnote)).foregroundStyle(Palette.ink2)
            }
        case .notInstalled:
            CCSettingsRow(title: "终端命令 cch", subtitle: "在 Mac 终端启动账号里的 Claude Code") {
                Button("启用") { model.installCLI() }.buttonStyle(.cc)
            }
        case .stale(let at):
            CCSettingsRow(title: "终端命令 cch", subtitle: Self.displayPath(at), mono: true) {
                HStack(spacing: 8) {
                    HStack(spacing: 5) { StatusDot(color: Palette.amber); Text("需修复") }
                        .font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                    Button("修复") { model.installCLI() }.buttonStyle(.cc)
                }
            }
        case .foreign(let at):
            CCSettingsRow(title: "终端命令 cch", subtitle: Self.displayPath(at), mono: true) {
                HStack(spacing: 5) { StatusDot(color: Palette.amber); Text("已被其他程序占用") }
                    .font(.cc(.footnote)).foregroundStyle(Palette.ink2)
            }
        case .installed(let at):
            VStack(alignment: .leading, spacing: 0) {
                CCSettingsRow(title: "终端命令 cch", subtitle: Self.displayPath(at), mono: true) {
                    HStack(spacing: 8) {
                        HStack(spacing: 5) { StatusDot(color: Palette.green); Text("已安装") }
                            .font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                        Button("移除") { model.uninstallCLI() }.buttonStyle(.cc)
                    }
                }
                if let hint = CLIInstaller.pathHint(for: at) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("终端找不到 cch？将下行加入 ~/.zprofile")
                            .font(.cc(.caption)).foregroundStyle(Palette.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            Text(hint).font(.cc(.caption, design: .monospaced)).foregroundStyle(Palette.ink)
                                .textSelection(.enabled).lineLimit(1)
                            Spacer(minLength: 4)
                            CCCopyLink(title: "复制") {
                                CCCopyLink.copyText(hint)
                            }
                            .id(hint)
                        }
                        Button("安装到系统目录（需管理员权限）") { model.installCLIAsAdmin() }.buttonStyle(.ccLink)
                    }
                    .padding(.horizontal, 11).padding(.vertical, 9)
                    // A white inset, so it does not stack a second gray on the group's surface.
                    .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Palette.cardSurface))
                    .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                    .padding(.horizontal, 12).padding(.bottom, 10)
                }
            }
        }
    }

    /// `~/…` instead of the full home path.
    static func displayPath(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
}

struct TierPreferenceRow: View {
    @Binding var selection: SizeTier

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("新账号的配置").font(.cc(.body, weight: .medium)).foregroundStyle(Palette.ink)
            TierSegmentedControl(selection: $selection)
        }
    }
}

/// Equal-width segments that fill the row.
struct TierSegmentedControl: View {
    @Binding var selection: SizeTier

    /// Horizontal space the control itself takes: outer padding plus the gaps between segments.
    static let chrome: CGFloat = CCSegmented<SizeTier>.chrome(size: .compact24, count: SizeTier.allCases.count)

    static func title(_ tier: SizeTier) -> String { "\(tier.label) \(tier.cpus) 核 / \(tier.memoryMiB / 1024) GB" }
    static func accessibilityLabel(_ tier: SizeTier) -> String {
        "\(tier.label)：\(tier.cpus) 核 CPU，\(tier.memoryMiB / 1024) GB 内存"
    }

    static func segmentLabel(_ tier: SizeTier, active: Bool) -> some View {
        CCSegmented<SizeTier>.segmentLabel(title(tier), active: active, size: .compact24)
    }

    var body: some View {
        CCSegmented(selection: $selection,
                    options: SizeTier.allCases.map { .init(value: $0, title: Self.title($0), accessibilityLabel: Self.accessibilityLabel($0)) },
                    size: .compact24)
            .accessibilityLabel("新账号的配置")
    }
}

/// 偏好设置「外观」 (#288): the App's light/dark (also pushed to every VM's browser) and the built-in
/// terminal's colors.
struct AppearancePreferenceRows: View {
    @EnvironmentObject var model: AppModel

    /// Fits 「跟随系统」 untruncated at the compact segment size.
    static let modeWidth: CGFloat = 240

    var body: some View {
        CCSettingsRow(title: "外观") {
            CCSegmented(selection: Binding(get: { model.global.appearance }, set: { model.setAppearance($0) }),
                        options: AppearanceMode.allCases.map { .init(value: $0, title: $0.label) },
                        size: .compact24)
                .frame(width: Self.modeWidth)
                .accessibilityLabel("外观")
        }
        CCGroupDivider()
        CCSettingsRow(title: "终端配色") {
            Picker("终端配色", selection: Binding(get: { model.global.terminalTheme }, set: { model.setTerminalTheme($0) })) {
                ForEach(TerminalThemeID.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
        if model.global.terminalTheme == .custom {
            CCGroupDivider()
            let colors = model.global.terminalCustomColors ?? .initial
            CCSettingsRow(title: "自定义配色", subtitle: Self.contrastHint(colors)) {
                HStack(spacing: 10) {
                    Text("Aa")
                        .font(.cc(.body, design: .monospaced))
                        .foregroundStyle(colors.foreground.color)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(colors.background.color, in: RoundedRectangle(cornerRadius: Radius.inline))
                        .accessibilityLabel("终端配色预览")
                    colorWell("背景", \.background)
                    colorWell("文字", \.foreground)
                    Button("恢复默认") { model.setTerminalCustomColors(.initial) }
                        .buttonStyle(.ccLinkQuiet)
                        .disabled(colors == .initial)
                }
            }
        }
    }

    static func contrastHint(_ colors: TerminalCustomColors) -> String? {
        colors.foreground.contrast(with: colors.background) < 4.5 ? "对比度偏低" : nil
    }

    private func colorWell(_ title: String, _ key: WritableKeyPath<TerminalCustomColors, RGB>) -> some View {
        ColorPicker(title, selection: Binding(
            get: { (model.global.terminalCustomColors ?? .initial)[keyPath: key].color },
            set: { color in
                var colors = model.global.terminalCustomColors ?? .initial
                colors[keyPath: key] = RGB(NSColor(color))
                model.setTerminalCustomColors(colors)
            }), supportsOpacity: false)
            .font(.cc(.footnote))
            .foregroundStyle(Palette.ink2)
    }
}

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
        CCSheet("偏好设置", bodySpacing: 16, onClose: { model.sheet = nil }) {
            TierPreferenceRow(selection: Binding(get: { model.global.defaultTier }, set: { model.setTier($0) }))
            row("运行环境", baseSubtitle, mono: false) {
                if setup.isWorking || setup.needsAttention || model.showsSetupPage {
                    Button(model.interfaceText(setup.isWorking ? "查看进度" : "准备…")) { model.sheet = .baseSetup }.buttonStyle(.cc)
                } else if model.baseUpdateAvailable {
                    Button(model.interfaceText("更新")) { model.updateBase() }.buttonStyle(.ccPrimary)
                        .disabled(model.claudeCache.isWorking)
                }
            }
            if !model.baseNeedsSetup { claudeRow }
            cliRow
            updateRow
            usageRow
        } footer: {
            Spacer()
            Button(model.interfaceText("完成")) { model.sheet = nil }.buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)
        }
        .onAppear { model.refreshDiskUsage() }
    }

    private var usage: MaintenanceCenter.DiskReport? { previewUsage ?? model.maintenance.usage }

    private var baseSubtitle: String {
        let version = model.baseVersion ?? "未安装"
        let cache = usage.map { DiskUsage.format($0.downloads) } ?? "正在计算…"
        let update = model.baseUpdateAvailable ? " · 有新版运行环境" : ""
        return model.interfaceFormat("版本 %@ · 下载缓存 %@%@", arguments: [model.interfaceText(version), model.interfaceText(cache), model.interfaceText(update)])
    }

    static let width: CGFloat = SheetLayout.standardWidth
    static let horizontalPadding: CGFloat = SheetLayout.horizontalPadding

    /// The App's own row is titled by name, so it never repeats Claude Code's 检查更新 button.
    static let appUpdateTitle = "cchouse"

    /// The cchouse update row's subtitle for each state.
    static func updateSubtitle(_ state: UpdateChecker.State, current: String, localize: (String) -> String = { $0 }) -> String {
        func message(_ key: String, _ arguments: String...) -> String { InterfaceTranslation.format(localize(key), arguments: arguments) }
        switch state {
        case .available(let v, _): return message("新版本 %@", v)
        case .checking: return localize("正在检查…")
        case .upToDate: return message("%@ · 已是最新", current)
        case .rateLimited(_, let seconds):
            guard let seconds, seconds > 0 else { return localize("检查次数用完") }
            let wait = seconds < 60 ? message("%@ 秒", String(seconds)) : message("%@ 分钟", String((seconds - 1) / 60 + 1))
            return message("检查受限，请约 %@后再试", wait)
        case .failed(let msg): return localize(msg)
        case .idle: return message("当前 %@", current)
        }
    }

    /// 偏好设置 → Claude Code, the line under the title.
    static func claudeSubtitle(_ state: ClaudeCache.State, installed: String?) -> String {
        switch state {
        case .working(let title, let detail, _): return detail.map { "\(title) · \($0)" } ?? title
        case .failed(let msg, _): return msg
        case .idle: return installed ?? "未下载"
        }
    }

    @ViewBuilder private var claudeRow: some View {
        let failed: Bool = { if case .failed = claudeCache.state { return true }; return false }()
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Claude Code").font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.ink)
                Text(model.interfaceText(Self.claudeSubtitle(claudeCache.state, installed: claudeCache.installedVersion)))
                    .font(.system(size: 12, design: claudeCache.state == .idle && claudeCache.isInstalled ? .monospaced : .default))
                    .foregroundStyle(failed ? Palette.red : Palette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                if case .working(_, _, let fraction?) = claudeCache.state {
                    WizardProgressBar(value: fraction).padding(.top, 4)
                }
            }
            Spacer(minLength: 12)
            if claudeCache.isWorking {
                Button(model.interfaceText("取消")) { model.cancelClaudeCode() }.buttonStyle(.cc)
            } else if claudeCache.isInstalled {
                Button(model.interfaceText("检查更新")) { model.downloadClaudeCode() }.buttonStyle(.cc).disabled(setup.isWorking)
            } else {
                Button(model.interfaceText(failed ? "重试" : "下载")) { model.downloadClaudeCode() }.buttonStyle(.ccPrimary)
                    .help(ClaudeCodeText.size).disabled(setup.isWorking)
            }
        }
    }

    @ViewBuilder private var updateRow: some View {
        let state = previewUpdate ?? model.maintenance.update
        row(Self.appUpdateTitle, Self.updateSubtitle(state, current: MaintenanceCenter.appVersion, localize: model.interfaceText)) {
            switch state {
            case .available(_, let page):
                Button(model.interfaceText("下载")) { model.maintenance.openReleasePage(page) }.buttonStyle(.ccPrimary)
            case .checking:
                ProgressView().controlSize(.small)
            case .upToDate:
                Button(model.interfaceText("检查")) { model.maintenance.checkForUpdates() }.buttonStyle(.cc)
            case .rateLimited(let page, _):
                Button(model.interfaceText("发布页")) { model.maintenance.openReleasePage(page) }.buttonStyle(.cc)
            case .failed:
                Button(model.interfaceText("重试")) { model.maintenance.checkForUpdates() }.buttonStyle(.cc)
            case .idle:
                Button(model.interfaceText("检查")) { model.maintenance.checkForUpdates() }.buttonStyle(.cc)
            }
        }
    }

    /// 磁盘占用: the total, with every item on a quieter line underneath.
    @ViewBuilder private var usageRow: some View {
        let u = usage
        VStack(alignment: .leading, spacing: 2) {
            row("磁盘占用", u.map { DiskUsage.format($0.total) } ?? "正在计算…") { EmptyView() }
            if let u {
                Text(Self.usageBreakdown(u, localize: model.interfaceText))
                    .font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static func usageBreakdown(_ u: MaintenanceCenter.DiskReport, localize: (String) -> String = { $0 }) -> String {
        ([(localize("运行环境"), u.base), (localize("下载缓存"), u.downloads)] + u.accounts.map { ($0.name, $0.bytes) })
            .map { "\($0.0) \(DiskUsage.format($0.1))" }.joined(separator: " · ")
    }

    @ViewBuilder private var cliRow: some View {
        switch previewCLIStatus ?? model.cliStatus {
        case .unavailable:
            row("终端命令 cch", "仅在 cchouse.app 中可安装") {
                HStack(spacing: 5) { StatusDot(color: Palette.grayDot); Text(model.interfaceText("不可用")) }
                    .font(.system(size: 12)).foregroundStyle(Palette.ink2)
            }
        case .notInstalled:
            row("终端命令 cch", "cch claude", mono: true) {
                Button(model.interfaceText("启用")) { model.installCLI() }.buttonStyle(.ccPrimary)
            }
        case .stale(let at):
            row("终端命令 cch", Self.displayPath(at), mono: true) {
                HStack(spacing: 8) {
                    HStack(spacing: 5) { StatusDot(color: Palette.amber); Text(model.interfaceText("需修复")) }
                        .font(.system(size: 12)).foregroundStyle(Palette.ink2)
                    Button(model.interfaceText("修复")) { model.installCLI() }.buttonStyle(.ccPrimary)
                }
            }
        case .foreign(let at):
            row("终端命令 cch", Self.displayPath(at), mono: true) {
                HStack(spacing: 5) { StatusDot(color: Palette.amber); Text(model.interfaceText("已被其他程序占用")) }
                    .font(.system(size: 12)).foregroundStyle(Palette.ink2)
            }
        case .installed(let at):
            VStack(alignment: .leading, spacing: 8) {
                row("终端命令 cch", Self.displayPath(at), mono: true) {
                    HStack(spacing: 8) {
                        HStack(spacing: 5) { StatusDot(color: Palette.green); Text(model.interfaceText("已安装")) }
                            .font(.system(size: 12)).foregroundStyle(Palette.ink2)
                        Button(model.interfaceText("移除")) { model.uninstallCLI() }.buttonStyle(.cc)
                    }
                }
                if let hint = CLIInstaller.pathHint(for: at) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(model.interfaceText("找不到 cch？加入 ~/.zprofile："))
                            .font(.system(size: 11.5)).foregroundStyle(Palette.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            Text(hint).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.ink)
                                .textSelection(.enabled).lineLimit(1)
                            Spacer(minLength: 4)
                            Button(model.interfaceText("复制")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(hint, forType: .string)
                            }
                            .buttonStyle(.ccLink)
                        }
                        Button(model.interfaceText("管理员安装")) { model.installCLIAsAdmin() }.buttonStyle(.ccLink)
                    }
                    .padding(.horizontal, 11).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.controlSurface))
                }
            }
        }
    }

    /// `~/…` instead of the full home path.
    static func displayPath(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    private func row<C: View>(_ title: String, _ sub: String, mono: Bool = false, @ViewBuilder _ c: () -> C) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.interfaceText(title)).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.ink)
                Text(mono ? sub : model.interfaceText(sub)).font(.system(size: 12, design: mono ? .monospaced : .default)).foregroundStyle(Palette.ink3)
            }
            Spacer()
            c()
        }
    }
}

/// 偏好设置「新账号的配置」: title and description on top, the tiers full width below, so
/// neither has to share the sheet's width with the other (issue #7).
struct TierPreferenceRow: View {
    @EnvironmentObject private var model: AppModel
    @Binding var selection: SizeTier

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.interfaceText("新账号的配置")).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.ink)
                Text(model.interfaceText("仅影响新账号")).font(.system(size: 12)).foregroundStyle(Palette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            TierSegmentedControl(selection: $selection)
        }
    }
}

/// Equal-width segments that fill the row.
struct TierSegmentedControl: View {
    @EnvironmentObject private var model: AppModel
    @Binding var selection: SizeTier

    /// Horizontal space the control itself takes: outer padding plus the gaps between segments.
    static let chrome: CGFloat = CCSegmented<SizeTier>.chrome(size: .compact24, count: SizeTier.allCases.count)

    static func localizedTitle(_ tier: SizeTier, model: AppModel) -> String {
        model.interfaceFormat("%@ %@ 核 / %@ GB", arguments: [model.interfaceText(tier.label), String(tier.cpus), String(tier.memoryMiB / 1024)])
    }

    static func title(_ tier: SizeTier) -> String { "\(tier.label) \(tier.cpus) 核 / \(tier.memoryMiB / 1024) GB" }
    static func accessibilityLabel(_ tier: SizeTier) -> String {
        "\(tier.label)：\(tier.cpus) 核 CPU，\(tier.memoryMiB / 1024) GB 内存"
    }

    static func segmentLabel(_ tier: SizeTier, active: Bool) -> some View {
        CCSegmented<SizeTier>.segmentLabel(title(tier), active: active, size: .compact24)
    }

    var body: some View {
        CCSegmented(selection: $selection,
                    options: SizeTier.allCases.map { .init(value: $0, title: Self.localizedTitle($0, model: model), accessibilityLabel: model.interfaceFormat("%@：%@ 核 CPU，%@ GB 内存", arguments: [model.interfaceText($0.label), String($0.cpus), String($0.memoryMiB / 1024)])) },
                    size: .compact24)
            .accessibilityLabel(model.interfaceText("新账号的配置"))
    }
}

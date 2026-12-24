import AppKit
import CCHCore
import SwiftUI

struct PreferencesSheet: View {
    @EnvironmentObject var model: AppModel
    /// Observed directly: a download started on the first screen keeps changing it while this sheet is open.
    @ObservedObject var setup: BaseSetup
    /// Same for the shared Claude Code download (started on the setup page or the 概览 banner).
    @ObservedObject var claudeCache: ClaudeCache
    var previewUpdate: AppUpdatePresentation? = nil
    /// Offscreen snapshots pin the machine-dependent rows.
    var previewCLIStatus: CLIInstaller.Status? = nil
    var previewUsage: MaintenanceCenter.DiskReport? = nil
    var previewRelayPresets: [RelayPresetSummary]? = nil

    @State private var renamingPresetID: UUID? = nil
    @State private var renameDraft = ""
    @State private var presetActionError: String? = nil
    @State private var defaultError: String?

    var body: some View {
        CCSheet("设置", bodySpacing: 12, onClose: { model.sheet = nil }) {
            CCGroupBox { AppearancePreferenceRows() }
            if model.baseNeedsSetup { CCGroupBox { baseSetupRow } }

            sectionTitle("终端")
            CCGroupBox {
                TerminalPreferenceRows()
                if !model.baseNeedsSetup {
                    CCGroupDivider()
                    claudeRow
                }
                CCGroupDivider()
                cliRow
                if let error = model.cliError {
                    NoteBox(tone: .red, text: error).padding(.horizontal, 12).padding(.bottom, 10)
                }
                if model.showsDefaultControls {
                    CCGroupDivider()
                    CCSettingsRow(title: "命令行默认环境") {
                        Menu {
                            ForEach(model.runtimes) { rt in
                                Button {
                                    guard model.runtime(rt.id) === rt else { return }
                                    do {
                                        try model.setDefaultAccount(rt)
                                        defaultError = nil
                                    } catch {
                                        defaultError = UserErrorFormatter.prefixed("设为默认环境失败", error)
                                    }
                                } label: {
                                    if model.isDefault(rt) { Label(rt.config.displayName, systemImage: "checkmark") }
                                    else { Text(rt.config.displayName) }
                                }
                            }
                        } label: {
                            Text(model.runtimes.first(where: { model.isDefault($0) })?.config.displayName ?? "未选择")
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 180)
                        .accessibilityLabel("命令行默认环境")
                    }
                    if let defaultError {
                        NoteBox(tone: .red, text: defaultError).padding(.horizontal, 12).padding(.bottom, 10)
                    }
                }
            }

            sectionTitle("应用更新")
            CCGroupBox { updateRow }
            if !relayPresets.isEmpty {
                CCGroupBox { relayPresetsSection }
            }
            usageRow
        } footer: {
            Spacer()
            Button("完成") { model.sheet = nil }.buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)
        }
        .onAppear {
            model.clearCLIError()
            model.refreshDiskUsage()
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.cc(.body, weight: .semibold))
            .foregroundStyle(Palette.ink)
            .padding(.leading, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    private var usage: MaintenanceCenter.DiskReport? { previewUsage ?? model.maintenance.usage }
    private var relayPresets: [RelayPresetSummary] { previewRelayPresets ?? model.relayPresetSummaries }

    static let width: CGFloat = SheetLayout.standardWidth
    static let horizontalPadding: CGFloat = SheetLayout.horizontalPadding

    static let appUpdateTitle = "cchouse"
    static let autoCheckTitle = "自动检查更新"
    static let autoDownloadTitle = "自动下载，退出时安装"

    /// The cchouse update row's subtitle for each availability / reminder state.
    static func updateSubtitle(_ state: AppUpdatePresentation, current: String) -> String {
        if case .unavailable(let suppression) = state.availability {
            return "当前版本 \(current) · \(suppression.notice)"
        }
        if let deferred = state.deferredStatusMessage, !deferred.isEmpty {
            return deferred
        }
        if let version = state.pendingReminderVersion, !version.isEmpty {
            return "有新版本 \(version)"
        }
        return state.automaticallyChecksForUpdates
            ? "当前版本 \(current) · 每天自动检查"
            : "当前版本 \(current) · 手动检查"
    }

    /// 设置 → Claude Code, the line under the title.
    static func claudeSubtitle(_ state: ClaudeCache.State, installed: String?) -> String {
        switch state {
        case .working(let title, let detail, _): return detail.map { "\(title) · \($0)" } ?? title
        case .failed(let msg, _): return msg
        case .idle: return installed.map { "当前版本 \($0)" } ?? "未下载"
        }
    }

    @ViewBuilder private var baseSetupRow: some View {
        CCSettingsRow(title: "系统组件",
                      subtitle: setup.isWorking ? "正在准备…" : "缺少系统组件，暂无法新建、恢复或重置环境") {
            Button(setup.isWorking ? "查看进度…" : "准备系统组件…") {
                model.openBaseSetup()
            }
            .buttonStyle(.cc)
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
        let state = previewUpdate ?? model.updater.presentation
        let autoCheckBinding = Binding(
            get: { state.controlsEnabled && state.automaticallyChecksForUpdates },
            set: { model.updater.automaticallyChecksForUpdates = $0 }
        )
        let autoDownloadBinding = Binding(
            get: { state.autoDownloadEnabled && state.automaticallyDownloadsUpdates },
            set: { model.updater.automaticallyDownloadsUpdates = $0 }
        )
        VStack(alignment: .leading, spacing: 0) {
            CCSettingsRow(title: Self.appUpdateTitle, subtitle: Self.updateSubtitle(state, current: MaintenanceCenter.appVersion)) {
                if state.hasPendingReminder {
                    Button("查看更新") { model.updater.openPendingReminder() }.buttonStyle(.cc)
                } else {
                    Button("检查更新") { model.updater.checkForUpdates() }
                        .buttonStyle(.cc)
                        .disabled(!state.canCheckForUpdates)
                }
            }
            if state.availability.isAvailable, let failure = state.lastDownloadFailure {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(failure.inlineMessage)
                        .font(.cc(.footnote))
                        .foregroundStyle(Palette.amber)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 4) {
                        Button("重试") { model.updater.checkForUpdates() }
                            .buttonStyle(.ccLink)
                            .disabled(!state.canCheckForUpdates)
                        Button("前往官网下载") { model.updater.openDownloadPage() }
                            .buttonStyle(.ccLink)
                    }
                    .fixedSize()
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            CCGroupDivider()
            CCSettingsRow(title: Self.autoCheckTitle) {
                Toggle(Self.autoCheckTitle, isOn: autoCheckBinding)
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
                    .accessibilityLabel(Self.autoCheckTitle)
                    .disabled(!state.controlsEnabled)
            }
            CCGroupDivider()
            CCSettingsRow(title: Self.autoDownloadTitle) {
                Toggle(Self.autoDownloadTitle, isOn: autoDownloadBinding)
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
                    .accessibilityLabel(Self.autoDownloadTitle)
                    .disabled(!state.autoDownloadEnabled)
            }
        }
    }

    private var usageRow: some View {
        HStack {
            Text("磁盘占用")
            Spacer()
            Text(Self.diskUsageText(usage)).monospacedDigit()
        }
        .font(.cc(.footnote))
        .foregroundStyle(Palette.ink2)
        .padding(.horizontal, 2)
    }

    @ViewBuilder private var relayPresetsSection: some View {
        HStack {
            Text("常用前置中转")
                .font(.cc(.footnote, weight: .medium))
                .foregroundStyle(Palette.ink2)
            Spacer()
            Text("\(relayPresets.count) 个")
                .font(.cc(.caption))
                .monospacedDigit()
                .foregroundStyle(Palette.ink3)
        }
        .padding(.horizontal, 12)
        .padding(.top, 9)
        .padding(.bottom, 6)
        ForEach(Array(relayPresets.enumerated()), id: \.element.id) { index, preset in
            if index > 0 { CCGroupDivider() }
            relayPresetRow(preset)
        }
        if let error = presetActionError {
            NoteBox(tone: .red, text: error)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
        }
    }

    @ViewBuilder private func relayPresetRow(_ preset: RelayPresetSummary) -> some View {
        if renamingPresetID == preset.id {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    CCTextField(text: $renameDraft, placeholder: "输入预设名称", accessibilityLabel: "预设名称",
                                selectAllOnAppear: true)
                    Button("保存") { commitPresetRename(preset.id) }
                        .buttonStyle(.cc)
                        .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("取消") {
                        renamingPresetID = nil
                        renameDraft = ""
                        presetActionError = nil
                    }
                    .buttonStyle(.ccLinkQuiet)
                }
                Text(preset.detailLabel)
                    .font(.cc(.caption, design: .monospaced))
                    .foregroundStyle(Palette.ink3)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        } else {
            CCSettingsRow(title: preset.name, subtitle: preset.detailLabel, mono: true) {
                HStack(spacing: 6) {
                    Button("重命名") {
                        presetActionError = nil
                        renameDraft = preset.name
                        renamingPresetID = preset.id
                    }
                    .buttonStyle(.ccLink)
                    Button("删除") { deletePreset(preset.id) }
                        .buttonStyle(.ccLinkQuiet)
                }
            }
        }
    }

    private func commitPresetRename(_ id: UUID) {
        do {
            _ = try model.renameRelayPreset(id, to: renameDraft)
            renamingPresetID = nil
            renameDraft = ""
            presetActionError = nil
        } catch {
            presetActionError = AccountErrorPresentation.message(error)
        }
    }

    private func deletePreset(_ id: UUID) {
        do {
            _ = try model.deleteRelayPreset(id)
            if renamingPresetID == id {
                renamingPresetID = nil
                renameDraft = ""
            }
            presetActionError = nil
        } catch {
            presetActionError = AccountErrorPresentation.message(error)
        }
    }

    static func diskUsageText(_ usage: MaintenanceCenter.DiskReport?) -> String {
        guard let usage else { return "正在计算…" }
        return usage.total == 0 ? "0 MB" : "共 \(DiskUsage.format(usage.total))"
    }

    @ViewBuilder private var cliRow: some View {
        switch previewCLIStatus ?? model.cliStatus {
        case .unavailable:
            CCSettingsRow(title: "终端命令 cch", subtitle: "仅在 cchouse.app 中可安装") {
                HStack(spacing: 5) { StatusDot(color: Palette.grayDot); Text("不可用") }
                    .font(.cc(.footnote)).foregroundStyle(Palette.ink2)
            }
        case .notInstalled:
            CCSettingsRow(title: "终端命令 cch", subtitle: "在 Mac 终端启动环境里的 Claude Code") {
                Button("启用") { model.installCLI() }.buttonStyle(.cc).disabled(model.cliBusy)
            }
        case .stale(let at):
            CCSettingsRow(title: "终端命令 cch", subtitle: Self.displayPath(at), mono: true) {
                HStack(spacing: 8) {
                    HStack(spacing: 5) { StatusDot(color: Palette.amber); Text("需修复") }
                        .font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                    Button("修复") { model.installCLI() }.buttonStyle(.cc).disabled(model.cliBusy)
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
                        Button("移除") { model.uninstallCLI() }.buttonStyle(.cc).disabled(model.cliBusy)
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
                        Button("安装到系统目录（需管理员权限）") { model.installCLIAsAdmin() }
                            .buttonStyle(.ccLink)
                            .padding(.leading, -5)
                            .disabled(model.cliBusy)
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

/// 设置「外观」 (#288): the App's light/dark (also pushed to every VM's browser) and the built-in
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
    }

    static func contrastHint(_ colors: TerminalCustomColors) -> String? {
        colors.foreground.contrast(with: colors.background) < 4.5 ? "对比度偏低" : nil
    }
}

private struct TerminalPreferenceRows: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var font = TerminalFontPreference.shared

    var body: some View {
        CCSettingsRow(title: "配色") {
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
            let contrastWarning = AppearancePreferenceRows.contrastHint(colors)
            CCSettingsRow(title: "自定义配色", subtitle: contrastWarning,
                          subtitleColor: contrastWarning == nil ? Palette.ink2 : Palette.amber) {
                HStack(spacing: 10) {
                    Text("Aa")
                        .font(.cc(.body, design: .monospaced))
                        .foregroundStyle(colors.foreground.color)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(colors.background.color, in: RoundedRectangle(cornerRadius: Radius.inline, style: .continuous))
                        .hairlineBorder(RoundedRectangle(cornerRadius: Radius.inline, style: .continuous), Palette.hairline2)
                        .accessibilityLabel("终端配色预览")
                    colorWell("背景", \.background)
                    colorWell("文字", \.foreground)
                    Button("恢复默认") { model.setTerminalCustomColors(.initial) }
                        .buttonStyle(.ccLinkQuiet)
                        .disabled(colors == .initial)
                }
            }
        }
        CCGroupDivider()
        CCSettingsRow(title: "字号") {
            Stepper {
                Text("\(Int(font.size)) pt").monospacedDigit()
            } onIncrement: {
                font.zoomIn()
            } onDecrement: {
                font.zoomOut()
            }
            .fixedSize()
            .accessibilityLabel("终端字号")
            .accessibilityValue("\(Int(font.size)) pt")
        }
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

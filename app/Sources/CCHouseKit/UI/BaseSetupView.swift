import CCHCore
import SwiftUI

/// Approximate size of the shared Claude Code download (偏好设置 help).
enum ClaudeCodeText {
    static let size = "约 140 MB"
}

/// 「正在准备 cchouse」: the main window's first screen while base/ or Claude Code is missing, and the
/// 偏好设置 → 运行环境 sheet. One progress for the whole setup: the official runtime archive (its SHA-256 is
/// pinned in the app and checked before anything is extracted), then Claude Code; a mirror URL and local
/// import sit under 其他来源.
struct BaseSetupView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var setup: BaseSetup
    @ObservedObject var claudeCache: ClaudeCache
    /// Presented as a sheet (close button, no canvas) rather than as the main page.
    var inSheet = false
    var runtimeRequested = false
    /// Offscreen snapshots / layout tests (UXSnapshotTests): fixed facts instead of the live objects, no auto-start.
    var preview: Facts? = nil

    /// The live state the screen is decided from (or `preview`); SetupScreenSpec turns it into what is shown.
    struct Facts: Equatable {
        var baseAvailable: Bool
        var baseOutdated: Bool
        var baseUpdateAvailable = false
        var baseVersion: String? = nil
        var claudeInstalled = false
        var claudeDeferred = false
        var hasDownloadProblem = false
        var base: BaseSetup.State = .idle
        var phase: BaseSetup.Phase = .idle
        var claude: ClaudeCache.State = .idle
        /// Issue #24/#52: the user stopped the runtime download (BaseSetup.downloadPaused).
        var downloadPaused = false

        var baseWorking: Bool { if case .working = base { return true }; return false }
        var claudeWorking: Bool { if case .working = claude { return true }; return false }

        var baseFailed: Bool { if case .failed = base { return true }; return false }

        func snapshot(_ surface: Surface, runtimeRequested: Bool = false) -> SetupSnapshot {
            SetupSnapshot(baseAvailable: baseAvailable, baseOutdated: baseOutdated, baseUpdateAvailable: baseUpdateAvailable,
                          claudeInstalled: claudeInstalled, claudeDeferred: claudeDeferred, setupWorking: baseWorking,
                          claudeWorking: claudeWorking, hasDownloadProblem: hasDownloadProblem,
                          runtimeRequested: runtimeRequested, baseFailed: baseFailed, downloadPaused: downloadPaused,
                          surface: surface)
        }
    }

    private var facts: Facts { preview ?? Self.liveFacts(model) }

    static func liveFacts(_ model: AppModel) -> Facts {
        let setup = model.baseSetup!
        let claudeCache = model.claudeCache
        return Facts(baseAvailable: model.baseAvailable, baseOutdated: model.baseOutdated,
                     baseUpdateAvailable: model.baseUpdateAvailable, baseVersion: model.baseVersion,
                     claudeInstalled: claudeCache.isInstalled, claudeDeferred: model.claudeSetupDeferred,
                     hasDownloadProblem: setup.downloadProblem != nil,
                     base: setup.state, phase: setup.phase, claude: claudeCache.state, downloadPaused: setup.downloadPaused)
    }

    /// Title, step, button titles and auto action: the same derivation docs/ux/matrix/setup.* is generated from.
    private var spec: SetupScreenSpec {
        SetupScreenSpec.derive(facts.snapshot(inSheet ? .sheet : .page, runtimeRequested: runtimeRequested))
    }

    var body: some View {
        if inSheet {
            VStack(spacing: 0) {
                HStack {
                    Text(title).font(.system(size: 16, weight: .semibold)).tracking(-0.2).foregroundStyle(Palette.ink)
                    Spacer()
                    // Closing only hides the sheet: a running download / install continues in the background
                    // (偏好设置 → 运行环境 →「进度」brings it back); stopping it is the separate cancel button.
                    Button { model.sheet = nil } label: { Image(systemName: "xmark").font(.system(size: 12, weight: .medium)) }
                        .buttonStyle(IconButtonStyle())
                        .keyboardShortcut(.cancelAction)
                        .help("关闭")
                }
                .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 14)
                content.padding(.horizontal, 22).padding(.bottom, 22)
            }
            .frame(width: 460)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color.white)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(LinearGradient(colors: [Color(hex: 0x2B8FFF), Color(hex: 0x0066D6)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .shadow(color: Palette.accent.opacity(0.24), radius: 8, x: 0, y: 4)
                    Image(systemName: "house.fill").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                }
                .frame(width: 42, height: 42)
                .padding(.bottom, 18)
                Text(title).font(.system(size: 20, weight: .semibold)).tracking(-0.35).foregroundStyle(Palette.ink).padding(.bottom, 20)
                content
            }
            .padding(30)
            .frame(width: 460)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white)
                    .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.03), radius: 2, x: 0, y: 1)
                    .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.06), radius: 14, x: 0, y: 6)
            )
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.5))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.canvas)
            .onAppear(perform: autoStartIfNeeded)
        }
    }

    @State private var advanced = false
    @State private var autoStarted = false

    private func autoStartIfNeeded() {
        guard !inSheet, preview == nil, !autoStarted else { return }
        autoStarted = true
        switch spec.autoAction {
        case .downloadBase: setup.startDownload(resume: true)
        case .downloadClaude: model.downloadClaudeCode()
        case .none: break
        }
    }

    /// One title for the whole first setup (runtime environment, then Claude Code): no steps, no copy paragraph.
    private var title: String { spec.title }
    /// Runtime environment ready, Claude Code still missing: only the Claude Code download is left
    /// (never the runtime again); an old runtime environment is always updated first.
    private var claudeStep: Bool { spec.claudeStep }

    @ViewBuilder private var content: some View {
        if claudeStep {
            claudeContent
        } else {
            switch facts.base {
            case .working(let t, let detail, let fraction):
                progress(Self.progressStatus(title: t, detail: detail), fraction, canCancel: facts.phase.canCancel) { setup.cancel() }
            case .idle, .failed:
                form
            }
        }
    }

    /// The Claude Code half of the setup: progress, or 下载 / 重试 with 「稍后」 as the way out.
    @ViewBuilder private var claudeContent: some View {
        switch facts.claude {
        case .working(let t, let detail, let fraction):
            progress(Self.progressStatus(title: t, detail: detail), fraction, canCancel: true) { model.cancelClaudeCode() }
        case .idle, .failed:
            VStack(alignment: .leading, spacing: 12) {
                if case .failed(let msg, let detail) = facts.claude { FailureNote(message: msg, detail: detail) }
                Button { model.downloadClaudeCode() } label: {
                    Text(spec.primaryTitle(resumable: false, failed: claudeFailed)).frame(maxWidth: .infinity)
                }
                .buttonStyle(CCButtonStyle(kind: .primary, large: true))
                .keyboardShortcut(.defaultAction)
                HStack {
                    Spacer()
                    Button(SetupScreenSpec.laterTitle) { model.deferClaudeCode() }.buttonStyle(.ccGhost)
                    Spacer()
                }
            }
        }
    }

    private var claudeFailed: Bool { if case .failed = facts.claude { return true }; return false }

    /// The line under the bar: the download's `已下载 / 总量 MB · 速度 MB/s`, else one short word for
    /// what runs now (verifying, unpacking and installing are all 「正在安装…」 to the user).
    static func progressStatus(title: String, detail: String?) -> String {
        if let detail, detail.contains("MB") { return detail }
        if title.contains("取消") { return "正在取消…" }
        if title.contains("校验") || title.contains("解压") || title.contains("安装") || title.contains("复制") {
            return "正在安装…"
        }
        if title.contains("下载") || title.contains("连接") { return "正在下载…" }
        return "正在安装…"
    }

    @ViewBuilder private func progress(_ status: String, _ fraction: Double?, canCancel: Bool,
                                       cancel: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let fraction {
                WizardProgressBar(value: fraction)
            } else {
                ProgressView().progressViewStyle(.linear).controlSize(.small).tint(Palette.accent)
            }
            HStack {
                Text(status).font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.ink3)
                    .lineLimit(1)
                Spacer()
                Button(SetupScreenSpec.cancelTitle, action: cancel).buttonStyle(.cc).disabled(!canCancel)
            }
        }
    }

    private var baseFailed: Bool { if case .failed = facts.base { return true }; return false }

    /// 下载 / 更新 / 继续下载 / 重新下载 / 重试: the size is in the progress line, not on the button.
    private var primaryLabel: String { spec.primaryTitle(resumable: setup.resumable != nil, failed: baseFailed) }

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            if case .failed(let msg, let detail) = facts.base { FailureNote(message: msg, detail: detail) }
            Button { setup.startDownload(resume: true) } label: {
                Text(primaryLabel).frame(maxWidth: .infinity)
            }
            .buttonStyle(CCButtonStyle(kind: .primary, large: true))
            .keyboardShortcut(.defaultAction)
            .disabled(setup.downloadProblem != nil)
            // Issue #8: with 其他来源 folded, the reason the button is disabled (and the way back) stays in view.
            if let p = Self.foldedProblem(setup.downloadProblem, advancedVisible: advancedVisible) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(p).font(.system(size: 12)).foregroundStyle(Palette.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    restoreButton
                }
            }

            DisclosureGroup(isExpanded: Binding(get: { advancedVisible }, set: { advanced = $0 })) {
                advancedOptions.padding(.top, 10)
            } label: {
                Text("其他来源").font(.system(size: 12)).foregroundStyle(Palette.ink3)
            }
            .tint(Palette.ink3)
        }
    }

    private var advancedVisible: Bool { advanced || setup.needsSource }

    /// The download problem to show beside the primary button: only while 其他来源 (which shows it under the link) is folded.
    static func foldedProblem(_ problem: String?, advancedVisible: Bool) -> String? {
        advancedVisible ? nil : problem
    }

    /// 「恢复默认」 is offered whenever the link is not the built-in one (and there is one).
    static func offersRestore(url: String, official: String = BaseSetup.defaultURL) -> Bool {
        !official.isEmpty && url.trimmingCharacters(in: .whitespacesAndNewlines) != official
    }

    @ViewBuilder private var restoreButton: some View {
        if Self.offersRestore(url: setup.url) {
            Button("恢复默认") { setup.url = BaseSetup.defaultURL; setup.sha256 = "" }.buttonStyle(.cc)
        }
    }

    @ViewBuilder private var advancedOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            NodeField(text: $setup.url, placeholder: "https://…/cchouse-base-arm64.tar.zst")
            // The official URL's hash is pinned in the app: no field to show or edit.
            if !setup.usesOfficialSHA256 {
                NodeField(text: $setup.sha256, placeholder: "SHA-256（可选）")
            }
            if let p = setup.downloadProblem {
                Text(p).font(.system(size: 12)).foregroundStyle(setup.needsSource ? Palette.amber : Palette.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                restoreButton
                if setup.resumable != nil {
                    // Only drops the resume point: a paused download stays paused until the user starts it again.
                    Button("重新下载") { setup.discardResume() }.buttonStyle(.cc)
                }
                Spacer(minLength: 0)
                Button("从文件导入…") { setup.chooseImport() }.buttonStyle(.cc)
            }
        }
    }
}

/// A failure in plain words, with the technical reason folded underneath (for bug reports).
struct FailureNote: View {
    let message: String
    let detail: String?
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ErrorNote(text: message)
            if let detail, !detail.isEmpty {
                DisclosureGroup(isExpanded: $open) {
                    Text(detail).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.ink3)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text("详细原因").font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
                }
                .tint(Palette.ink3)
            }
        }
    }
}

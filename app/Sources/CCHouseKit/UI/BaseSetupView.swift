import CCHCore
import SwiftUI

/// Approximate size of the shared Claude Code download (偏好设置 help).
enum ClaudeCodeText {
    static let size = "约 140 MB"
}

struct BaseSetupView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var setup: BaseSetup
    /// Presented as a sheet (close button, no canvas) rather than as the main page.
    var inSheet = false
    /// Offscreen snapshots / layout tests (UXSnapshotTests): fixed facts instead of the live objects, no auto-start.
    var preview: Facts? = nil

    var backToReview: (() -> Void)? = nil

    struct Facts: Equatable {
        var updating = false
        var state: BaseSetup.State = .idle
        var downloadPaused = false
        var hasPartial = false
        var cancelling = false
    }

    private var facts: Facts {
        preview ?? Facts(updating: model.baseAvailable && model.baseUpdateAvailable, state: setup.state,
                         downloadPaused: setup.downloadPaused, hasPartial: setup.hasPartial, cancelling: setup.cancelling)
    }

    private var spec: SetupScreenSpec {
        let working: Bool
        let failed: Bool
        switch facts.state {
        case .working: working = true; failed = false
        case .failed: working = false; failed = true
        case .idle: working = false; failed = false
        }
        return .derive(.init(surface: inSheet ? .sheet : .page, needsSetup: model.showsSetupPage,
                             updating: facts.updating, working: working, failed: failed,
                             paused: facts.downloadPaused, hasPartial: facts.hasPartial))
    }

    private var title: String { spec.title }

    var body: some View {
        if inSheet {
            // Closing (× / Esc) only hides the sheet: a running download / install continues in the background
            // (偏好设置 → 运行环境 →「查看进度」brings it back); stopping it is the separate 取消 button.
            CCSheet(model.interfaceText(model.interfaceText(title)), onClose: { model.sheet = nil }) { content }
        } else {
            ViewThatFits(in: .vertical) {
                page
                ScrollView { page }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Palette.canvas)
        }
    }

    private var paused: Bool {
        facts.state == .idle && facts.downloadPaused
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(model.interfaceText(model.interfaceText(title))).font(.system(size: 26, weight: .bold))
                        .foregroundStyle(Color(hex: 0x182B47))
                    Text(model.words("运行环境保存在这台 Mac 上，之后添加账号时可以复用。",
                                     "This Mac keeps the runtime so future accounts can reuse it."))
                        .foregroundStyle(Color(hex: 0x40546B)).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                transferArtwork
            }
            .padding(22)
            .background(LinearGradient(colors: [Color(hex: paused ? 0xF7EBD5 : 0xDEEBFA), Color(hex: 0xEDF1F5)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 16))
            VStack(alignment: .leading, spacing: 16) {
                if paused {
                    Label(facts.hasPartial ? model.words("已保留下载断点", "Saved partial download")
                                           : model.words("没有可续传的断点", "No partial download to resume"),
                          systemImage: "pause.circle.fill")
                        .font(.headline).foregroundStyle(Palette.amber)
                    Text(facts.hasPartial
                         ? model.words("继续下载会沿用已保存的文件片段。清除未完成的下载只会清除未完成的部分。",
                                       "Resume to reuse the saved files. Discarding a partial download clears only unfinished files.")
                         : model.words("重新下载会先检查本机缓存，已校验的组件可以直接使用。",
                                       "Downloading again checks the local cache first and reuses verified components."))
                        .foregroundStyle(Palette.ink2).fixedSize(horizontal: false, vertical: true)
                    Divider()
                }
                content
            }
            .padding(20).background(Palette.cardSurface, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Palette.hairline))
            VStack(alignment: .leading, spacing: 10) {
                Text(model.words("运行环境包含", "Inside the runtime")).font(.headline)
                HStack(alignment: .top, spacing: 10) {
                    component("cpu", name: model.words("Linux 系统", "Linux system"),
                              use: model.words("运行独立账号环境", "Runs each environment"), tint: Palette.infoText)
                    component("safari", name: model.words("内置浏览器", "Browser"),
                              use: model.words("使用 Claude 网页", "Opens Claude web"), tint: Palette.greenText)
                    component("terminal", name: "Claude Code",
                              use: model.words("在终端中工作", "Works in the terminal"), tint: Palette.amber)
                }
            }
            Button(model.words("查看使用说明", "Read the quick guide")) { model.sheet = .guide }
                .buttonStyle(.ccLink)
        }
        .frame(idealWidth: 600, maxWidth: 680, alignment: .leading)
        .padding(28)
    }

    private var transferArtwork: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(hex: 0xB4C8DF)).frame(width: 95, height: 56)
                .rotationEffect(.degrees(7)).offset(x: 8, y: -8)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 3) {
                    ForEach(0..<3) { _ in Circle().fill(.white.opacity(0.58)).frame(width: 4, height: 4) }
                }
                Image(systemName: "shippingbox").font(.system(size: 20))
            }
            .padding(10).frame(width: 96, height: 62, alignment: .leading)
            .foregroundStyle(.white)
            .background(Color(hex: 0x25405E), in: RoundedRectangle(cornerRadius: 10))
            .rotationEffect(.degrees(-5))
            Image(systemName: artworkSymbol).font(.system(size: 15, weight: .bold))
                .foregroundStyle(Color(hex: 0x4A3F30)).frame(width: 32, height: 32)
                .background(Color(hex: 0xF3D59D), in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.8), lineWidth: 2))
                .offset(x: 42, y: 20)
        }.frame(width: 124, height: 82).accessibilityHidden(true)
    }

    private var artworkSymbol: String {
        if paused { return "pause.fill" }
        if case .failed = facts.state { return "exclamationmark" }
        return "internaldrive"
    }

    private func component(_ icon: String, name: String, use: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon).font(.title3).foregroundStyle(tint)
            Text(name).font(.headline)
            Text(use).font(.caption).foregroundStyle(Palette.ink2).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.cardSurface, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch facts.state {
            case .working(let title, let detail, let fraction):
                HStack(alignment: .firstTextBaseline) {
                    Text(model.interfaceText(model.interfaceText(title))).font(.headline).foregroundStyle(Palette.ink)
                    if !inSheet, let fraction {
                        Spacer()
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                            .font(.title2.bold()).monospacedDigit().foregroundStyle(Palette.accent)
                    }
                }
                if let fraction { WizardProgressBar(value: fraction) }
                else { ProgressView().progressViewStyle(.linear) }
                if let detail { Text(model.interfaceText(detail)).font(.system(size: 12)).foregroundStyle(Palette.ink2).monospacedDigit() }
                Button(model.interfaceText(SetupScreenSpec.cancelTitle)) { setup.cancel() }
                    .buttonStyle(.cc).disabled(facts.cancelling)
            case .idle, .failed:
                if case .failed(let message, let detail) = facts.state { FailureNote(message: message, detail: detail) }
                actionButtons
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var actionButtons: some View {
        // Secondary left, primary right (docs/ux/README.md §5).
        HStack(spacing: 8) {
            if let backToReview, spec.allowsReturnToReview {
                Button(model.words("返回上一步", "Back to review"), action: backToReview)
                    .buttonStyle(.cc)
                    .accessibilityIdentifier("first-use.back-to-review")
                Spacer()
            }
            if facts.hasPartial {
                Button(model.interfaceText("清除未完成的下载")) { setup.discardResume() }.buttonStyle(.cc)
            }
            Button(model.interfaceText(spec.primaryTitle)) { model.startRuntimePreparation() }.buttonStyle(.ccPrimary)
                .keyboardShortcut(.defaultAction)
        }
    }
}

/// A failure in plain words, with the technical reason folded underneath (for bug reports).
struct FailureNote: View {
    @EnvironmentObject private var model: AppModel
    let message: String
    let detail: String?
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ErrorNote(text: message)
            if let detail, !detail.isEmpty {
                DisclosureGroup(isExpanded: $open) {
                    Text(model.interfaceText(detail)).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.ink3)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text(model.interfaceText("详细原因")).font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
                }
                .tint(Palette.ink3)
            }
        }
    }
}

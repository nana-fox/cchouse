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
            CCSheet(title, onClose: { model.sheet = nil }) { sheetContent }
        } else {
            OnboardingCardContainer {
                pageSetupHeader
                Rectangle()
                    .fill(Palette.hairline)
                    .frame(height: 0.5)
                    .padding(.vertical, 16)
                OnboardingGuide(selection: $model.onboardingSlide, surface: .setup)
            }
        }
    }

    @ViewBuilder private var pageSetupHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(LinearGradient(colors: [Color(hex: 0x2B8FFF), Color(hex: 0x0066D6)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    Image(systemName: "house.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 26, height: 26)

                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .tracking(-0.25)
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)

                Spacer(minLength: 12)

                switch facts.state {
                case .working:
                    Button(SetupScreenSpec.cancelTitle) { setup.cancel() }
                        .buttonStyle(.cc)
                        .disabled(facts.cancelling)
                case .idle, .failed:
                    actionButtons
                }
            }

            switch facts.state {
            case .working(let stepTitle, let detail, let fraction):
                if let fraction { WizardProgressBar(value: fraction) }
                else { ProgressView().progressViewStyle(.linear) }
                HStack(spacing: 8) {
                    Text(stepTitle)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Palette.ink)
                    Spacer(minLength: 8)
                    if let detail {
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(Palette.ink2)
                            .monospacedDigit()
                    }
                }
            case .failed(let message, let detail):
                FailureNote(message: message, detail: detail)
            case .idle:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var sheetContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch facts.state {
            case .working(let stepTitle, let detail, let fraction):
                Text(stepTitle).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.ink)
                if let fraction { WizardProgressBar(value: fraction) }
                else { ProgressView().progressViewStyle(.linear) }
                if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(Palette.ink2).monospacedDigit() }
                Button(SetupScreenSpec.cancelTitle) { setup.cancel() }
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
            if facts.hasPartial {
                Button("清除未完成的下载") { setup.discardResume() }.buttonStyle(.cc)
            }
            Button(spec.primaryTitle) { model.startRuntimePreparation() }.buttonStyle(.ccPrimary)
                .keyboardShortcut(.defaultAction)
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

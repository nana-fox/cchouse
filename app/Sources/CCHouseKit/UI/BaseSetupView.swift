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
        }
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch facts.state {
            case .working(let title, let detail, let fraction):
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.ink)
                if let fraction { WizardProgressBar(value: fraction) }
                else { ProgressView().progressViewStyle(.linear) }
                if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(Palette.ink2).monospacedDigit() }
                Button(SetupScreenSpec.cancelTitle) { setup.cancel() }
                    .buttonStyle(.cc).disabled(facts.cancelling)
            case .idle, .failed:
                if case .failed(let message, let detail) = facts.state { FailureNote(message: message, detail: detail) }
                HStack(spacing: 8) {
                    Button(spec.primaryTitle) { model.startRuntimePreparation() }.buttonStyle(.ccPrimary)
                    if facts.hasPartial {
                        Button("丢弃断点") { setup.discardResume() }.buttonStyle(.cc)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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

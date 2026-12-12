import AppKit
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
        var hasActiveWork = false
    }

    private var facts: Facts {
        preview ?? Facts(updating: model.baseAvailable && model.baseUpdateAvailable, state: setup.state,
                         downloadPaused: setup.downloadPaused, hasPartial: setup.hasPartial,
                         cancelling: setup.cancelling, hasActiveWork: setup.hasActiveWork)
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
            let footer = sheetFooter
            CCSheet(title, closeBindsEscape: !footer.bindsEscape, onClose: { model.sheet = nil }) {
                sheetContent
            } footer: {
                footer
            }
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

    /// A fixed 30 × 30 slot even without an icon, so the title never shifts.
    private var appBrandIcon: some View {
        Group {
            if let icon = AppBrandIcon.image {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Color.clear
            }
        }
        .frame(width: 30, height: 30)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var pageSetupHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                appBrandIcon

                Text(title)
                    .font(.cc(.title, weight: .semibold))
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
                        .font(.cc(.body, weight: .medium))
                        .foregroundStyle(Palette.ink)
                    Spacer(minLength: 8)
                    if let detail {
                        Text(detail)
                            .font(.cc(.footnote))
                            .foregroundStyle(Palette.ink2)
                            .monospacedDigit()
                    }
                }
            case .failed(let message, let detail):
                FailureNote(message: message, detail: detail)
            case .idle:
                if facts.downloadPaused {
                    Text(facts.hasPartial ? "已保留已下载部分，可随时继续下载。" : "下载已暂停，可随时重新下载。")
                        .font(.cc(.footnote))
                        .foregroundStyle(Palette.ink2)
                } else {
                    EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var sheetContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch facts.state {
            case .working(let stepTitle, let detail, let fraction):
                Text(stepTitle).font(.cc(.body, weight: .medium)).foregroundStyle(Palette.ink)
                if let fraction { WizardProgressBar(value: fraction) }
                else { ProgressView().progressViewStyle(.linear) }
                if let detail { Text(detail).font(.cc(.footnote)).foregroundStyle(Palette.ink2).monospacedDigit() }
            case .failed(let message, let detail):
                FailureNote(message: message, detail: detail)
            case .idle:
                if facts.downloadPaused {
                    Text(facts.hasPartial ? "已保留已下载部分，可随时继续下载。" : "下载已暂停，可随时重新下载。")
                        .font(.cc(.footnote))
                        .foregroundStyle(Palette.ink2)
                } else {
                    EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sheetFooter: CCSheetFooter {
        if case .working = facts.state {
            return CCSheetFooter(secondary: .init(title: SetupScreenSpec.cancelTitle, disabled: facts.cancelling) {
                setup.cancel()
            })
        }
        return CCSheetFooter(
            leading: facts.hasPartial ? .init(title: "清除未完成的下载", disabled: facts.hasActiveWork) { setup.discardResume() } : nil,
            secondary: .init(title: "关闭", cancels: true) { model.sheet = nil },
            primary: .init(title: spec.primaryTitle) { model.startRuntimePreparation() }
        )
    }

    @ViewBuilder private var actionButtons: some View {
        // Secondary left, primary right (docs/ux/README.md §5).
        HStack(spacing: 8) {
            if facts.hasPartial {
                Button("清除未完成的下载") { setup.discardResume() }.buttonStyle(.cc)
                    .disabled(facts.hasActiveWork)
            }
            Button(spec.primaryTitle) { model.startRuntimePreparation() }.buttonStyle(.ccPrimary)
                .keyboardShortcut(.defaultAction)
        }
    }
}

/// The app icon beside the setup page title. Resolved once per process: `body` re-evaluates on every
/// download progress tick, and AppIcon.icns is 1.7 MB on disk.
@MainActor
enum AppBrandIcon {
    private static var resolve: () -> NSImage? = { Bundle.main.image(forResource: "AppIcon") ?? NSApp?.applicationIconImage }
    private static var cached: NSImage??

    static var image: NSImage? {
        if let cached { return cached }
        let icon = resolve()
        cached = .some(icon)
        return icon
    }

    /// Tests: `swift test` has no app bundle. Runs `body` with `lookup` and an empty cache, then puts back the
    /// lookup and cache from before, whether `body` returns or throws.
    @discardableResult
    static func withLoaderForTesting<T>(_ lookup: @escaping () -> NSImage?, body: () throws -> T) rethrows -> T {
        let saved = (resolve, cached)
        resolve = lookup
        cached = nil
        defer { (resolve, cached) = saved }
        return try body()
    }
}

/// A failure in plain words, with the technical reason folded underneath (for bug reports).
struct FailureNote: View {
    let message: String
    let detail: String?
    @State private var open = false

    var body: some View {
        let hasDetail = detail.map { !$0.isEmpty } ?? false
        VStack(alignment: .leading, spacing: 6) {
            ErrorNote(text: message, showCopy: !hasDetail)
            if let detail, !detail.isEmpty {
                DisclosureGroup(isExpanded: $open) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(detail).font(.cc(.caption, design: .monospaced)).foregroundStyle(Palette.ink3)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HStack {
                            Spacer()
                            CCCopyLink(title: "复制错误信息") {
                                CCCopyLink.copyText("\(message)\n\(detail)")
                            }
                            .id("\(message)\n\(detail)")
                        }
                    }
                } label: {
                    Text("详细原因").font(.cc(.caption)).foregroundStyle(Palette.ink3)
                }
                .tint(Palette.ink3)
            }
        }
    }
}

import CCHCore
import SwiftUI

struct HostConnectConfirmationSheet: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let endpointSize: CGFloat = 48
    private static let dotSize: CGFloat = 4

    let spec: HostConnectConfirmationSpec
    let entry: PluginLibrary.Entry?
    let paths: CCHPaths
    var previewReduceMotion = false
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        CCSheet(spec.title, closeBindsEscape: false, width: HostConnectConfirmationSpec.width, onClose: onCancel) {
            endpoints
            HStack(spacing: 12) {
                Text(spec.currentConnectionLabel)
                    .fixedSize()
                Text(spec.currentAddress)
                    .font(.cc(.footnote, design: .monospaced))
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.cc(.footnote))
            .padding(10)
            .background(Palette.controlSurface, in: RoundedRectangle(cornerRadius: Radius.inline))
            Text(spec.message)
                .fixedSize(horizontal: false, vertical: true)
        } footer: {
            Spacer()
            Button(spec.cancelTitle, action: onCancel)
                .buttonStyle(.cc)
                .keyboardShortcut(.cancelAction)
            Button(spec.confirmTitle, action: onConfirm)
                .buttonStyle(.ccPrimary)
                .keyboardShortcut(.defaultAction)
        }
    }

    private var endpoints: some View {
        let stationary = reduceMotion || previewReduceMotion
        return HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 6) {
                Text(">_")
                    .font(.cc(.numeral(.m), weight: .semibold, design: .monospaced))
                    .foregroundStyle(Palette.hostConnectTerminalInk)
                    .frame(width: Self.endpointSize, height: Self.endpointSize)
                    .background(Palette.hostConnectTerminalSurface, in: RoundedRectangle(cornerRadius: Radius.field))
                    .accessibilityHidden(true)
                Text(HostConnectConfirmationSpec.sourceLabel)
                    .font(.cc(.footnote, weight: .medium))
            }
            .frame(maxWidth: .infinity)

            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: stationary)) { context in
                HStack(spacing: 6) {
                    ForEach(0..<3) { index in
                        let phase = context.date.timeIntervalSinceReferenceDate * 3 - Double(index) * 0.85
                        Circle()
                            .fill(Palette.amber)
                            .frame(width: Self.dotSize, height: Self.dotSize)
                            .opacity(stationary ? 0.48 : 0.48 + 0.25 * cos(phase))
                    }
                }
            }
            .frame(height: Self.endpointSize)
            .accessibilityHidden(true)

            VStack(spacing: 6) {
                PluginIconView(name: spec.pluginName, artifact: entry, paths: paths, size: Self.endpointSize, fillSlot: true)
                VStack(spacing: 3) {
                    Text(spec.pluginName)
                        .font(.cc(.footnote, weight: .medium))
                    Text(spec.accountLabel)
                        .font(.cc(.caption))
                        .foregroundStyle(Palette.ink3)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(Palette.ink)
        .multilineTextAlignment(.center)
    }
}

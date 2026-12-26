import SwiftUI

struct AccountEntrySheet: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var model: AppModel
    @StateObject private var wizard: NodeWizard
    @StateObject private var restoreFlow: RestoreFlow
    @State private var mode: AccountEntryMode
    @Binding private var afterDismiss: (() -> Void)?

    init(model: AppModel, mode: AccountEntryMode, prefill: String?, afterDismiss: Binding<(() -> Void)?> = .constant(nil)) {
        _afterDismiss = afterDismiss
        _wizard = StateObject(wrappedValue: NodeWizard(model: model, kind: .new, prefill: prefill))
        _restoreFlow = StateObject(wrappedValue: RestoreFlow(model: model))
        _mode = State(initialValue: mode)
    }

    init(wizard: NodeWizard, restoreFlow: RestoreFlow, mode: AccountEntryMode = .new) {
        _afterDismiss = .constant(nil)
        _wizard = StateObject(wrappedValue: wizard)
        _restoreFlow = StateObject(wrappedValue: restoreFlow)
        _mode = State(initialValue: mode)
    }

    var body: some View {
        let node = NodeSheetPage(wizard: wizard, afterDismiss: $afterDismiss)
        let restore = RestoreBackupSheet(flow: restoreFlow)
        let spec = AccountEntrySpec.derive(mode: mode, nodePhase: wizard.phase, restore: restoreFlow.spec)
        let isWorking = mode == .new ? node.isBuilding : restoreFlow.spec.isWorking
        let newFooter = node.footer(leading: spec.restoreLink.map { title in
            .init(title: title, symbol: "arrow.counterclockwise", disabled: !model.canCreateAccount) {
                switchMode(to: .restore)
            }
        })
        let footer = mode == .new ? newFooter : restore.footer
        CCSheet(spec.title, closeDisabled: isWorking, closeBindsEscape: !footer.bindsEscape, dismissDisabled: isWorking,
                bodySpacing: mode == .new ? 14 : 12, onClose: { model.sheet = nil }) {
            switch mode {
            case .new: node.content.transition(.opacity)
            case .restore: restore.content.transition(.opacity)
            }
        } footer: {
            footer.transition(.opacity)
        } leadingAccessory: {
            if let backLabel = spec.backLabel {
                Button { switchMode(to: .new) } label: {
                    Image(systemName: "arrow.left").font(.cc(.control, weight: .medium))
                }
                .buttonStyle(IconButtonStyle())
                .help(backLabel)
                .accessibilityLabel(backLabel)
                .transition(.opacity)
            }
        } trailingAccessory: {
            EmptyView()
        }
        .onChange(of: isWorking, initial: true) { model.sheetDismissDisabled = isWorking }
        .onChange(of: model.accountEntryRestoreRequest) {
            // ⇧⌘R while the sheet is open: only the 新建 edit page (the one showing 恢复备份) switches.
            if spec.restoreLink != nil { switchMode(to: .restore) }
        }
        .onDisappear {
            wizard.cancelCheck()
            restoreFlow.dismiss()
        }
    }

    private func switchMode(to mode: AccountEntryMode) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
            self.mode = mode
        }
    }
}

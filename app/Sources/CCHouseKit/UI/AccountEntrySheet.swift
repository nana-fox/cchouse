import SwiftUI

struct AccountEntrySheet: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var model: AppModel
    @StateObject private var wizard: NodeWizard
    @StateObject private var restoreFlow: RestoreFlow
    @State private var mode: AccountEntryMode

    init(model: AppModel, mode: AccountEntryMode, prefill: String?) {
        _wizard = StateObject(wrappedValue: NodeWizard(model: model, kind: .new, prefill: prefill))
        _restoreFlow = StateObject(wrappedValue: RestoreFlow(model: model))
        _mode = State(initialValue: mode)
    }

    init(wizard: NodeWizard, restoreFlow: RestoreFlow, mode: AccountEntryMode = .new) {
        _wizard = StateObject(wrappedValue: wizard)
        _restoreFlow = StateObject(wrappedValue: restoreFlow)
        _mode = State(initialValue: mode)
    }

    var body: some View {
        let node = NodeSheetPage(wizard: wizard)
        let restore = RestoreBackupSheet(flow: restoreFlow)
        let spec = AccountEntrySpec.derive(mode: mode, nodePhase: wizard.phase, restore: restoreFlow.spec)
        let isWorking = mode == .new ? node.isBuilding : restoreFlow.spec.isWorking
        let footerHasCancel = mode == .new ? wizard.phase == .checking : restoreFlow.spec.hasCancel
        CCSheet(spec.title, closeDisabled: isWorking, closeBindsEscape: !footerHasCancel, dismissDisabled: isWorking,
                bodySpacing: mode == .new ? 14 : 12, onClose: { model.sheet = nil }) {
            switch mode {
            case .new: node.content.transition(.opacity)
            case .restore: restore.content.transition(.opacity)
            }
        } footer: {
            switch mode {
            case .new:
                if let restoreLink = spec.restoreLink {
                    Button { switchMode(to: .restore) } label: {
                        Label(model.interfaceText(restoreLink), systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.cc)
                    .disabled(!model.canCreateAccount)
                    .transition(.opacity)
                }
                node.footer.transition(.opacity)
            case .restore:
                restore.footer.transition(.opacity)
            }
        } leadingAccessory: {
            if let backLabel = spec.backLabel {
                Button { switchMode(to: .new) } label: {
                    Image(systemName: "arrow.left").font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(IconButtonStyle())
                .help(model.interfaceText(backLabel))
                .accessibilityLabel(model.interfaceText(backLabel))
                .transition(.opacity)
            }
        } trailingAccessory: {
            EmptyView()
        }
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

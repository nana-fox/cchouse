import CCHCore
import SwiftUI

struct RenameAccountSheet: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    @State private var name: String
    @State private var saveError: String?
    private let originalName: String
    private let previewError: String?

    init(rt: AccountRuntime, initialName: String? = nil, previewError: String? = nil) {
        self.rt = rt
        self.originalName = rt.config.displayName
        self._name = State(initialValue: initialName ?? rt.config.displayName)
        self.previewError = previewError
    }

    var body: some View {
        let footer = CCSheetFooter(
            secondary: .init(title: "取消", cancels: true, perform: close),
            primary: .init(title: "保存", disabled: !canSave, perform: submit)
        )
        CCSheet("重命名环境", closeBindsEscape: !footer.bindsEscape, onClose: close) {
            CCFormField("环境名称") {
                CCTextField(text: $name, placeholder: "环境名称", error: displayedError, selectAllOnAppear: true)
                    .onSubmit { submit() }
            }
            Text("仅修改显示名称，终端命令与环境数据保持不变。")
                .font(.cc(.footnote))
                .foregroundStyle(Palette.ink3)
                .fixedSize(horizontal: false, vertical: true)
        } footer: {
            footer
        }
        .onChange(of: name) { _, _ in
            if saveError != nil { saveError = nil }
        }
    }

    private var existingOtherNames: [String] {
        model.runtimes.filter { $0.id != rt.id }.map(\.config.displayName)
    }

    private var normalizedName: String {
        AccountStore.normalizedDisplayName(name)
    }

    private var liveError: String? {
        if let refusal = rt.powerControl.renameRefusal { return refusal }
        return AccountStore.renameDisplayNameError(typed: name, existingOthers: existingOtherNames)?.description
    }

    private var displayedError: String? {
        liveError ?? saveError ?? previewError
    }

    private var canSave: Bool {
        liveError == nil && normalizedName != rt.config.displayName
    }

    private func close() {
        model.sheet = nil
    }

    private func submit() {
        guard canSave else { return }
        guard rt.config.displayName == originalName else {
            saveError = "环境名称已变化，请关闭后重试"
            return
        }
        do {
            let committed = try model.renameAccount(rt, to: name)
            model.sheet = nil
            model.showToast("已重命名为「\(committed.displayName)」")
        } catch {
            saveError = Self.errorMessage(error)
        }
    }

    static func errorMessage(_ error: Error) -> String {
        switch error as? AccountStore.StoreError {
        case .emptyDisplayName, .displayNameTooLong, .duplicateDisplayName, .quitting:
            return String(describing: error)
        case .staleConfig:
            return "环境配置已变化，请关闭后重试"
        case .notFound:
            return "环境已不存在"
        case .transactionPending, .resetPending, .bindingPending, .legacyOperationPending:
            return "环境正在执行其他操作，暂无法重命名"
        default:
            if error is DataLayout.Refusal { return "数据目录不可用，已保留原名称" }
            if let runtimeError = error as? RuntimeError { return runtimeError.description }
            return "保存失败，已保留原名称"
        }
    }
}

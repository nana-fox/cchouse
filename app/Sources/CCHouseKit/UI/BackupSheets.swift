import AppKit
import CCHCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 导出备份

struct ExportBackupSheet: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    enum Phase: Equatable {
        case form
        case working(AccountBackupCoordinator.ExportProgress)
        case failed(String)
        case done(URL)
    }

    @State private var passphrase = ""
    @State private var confirmPassphrase = ""
    @State private var showPassphrase = false
    @State private var copiedPassphrase = false
    @State private var phase: Phase
    @State private var activeTask: Task<Void, Never>?

    /// `previewPhase`: offscreen snapshots (UXSnapshotTests) start on a later page.
    init(rt: AccountRuntime, previewPhase: Phase? = nil) {
        self.rt = rt
        self._phase = State(initialValue: previewPhase ?? .form)
    }

    /// The form's standing note (docs/ux/README.md §8).
    static let browserPauseNote = "导出期间内置浏览器会短时暂停。"

    private var hasExportableSecret: Bool {
        ExportSheetSpec.includesNodeSecret(mode: rt.mode, needsBinding: NodeWizard.needsBinding(rt))
    }

    private var spec: ExportSheetSpec {
        .derive(phase: phase, mode: rt.mode, needsBinding: NodeWizard.needsBinding(rt),
                lifecycleRefusal: rt.lifecycleRefusal, stopping: rt.vmState == .stopping)
    }

    private var normalizedPassphrase: String {
        BackupContainer.normalizePassphrase(passphrase)
    }

    private var normalizedConfirm: String {
        BackupContainer.normalizePassphrase(confirmPassphrase)
    }

    private var formError: String? {
        if normalizedPassphrase.isEmpty { return nil }
        if normalizedPassphrase.count < BackupContainer.minPassphraseLength {
            return "口令至少需要 \(BackupContainer.minPassphraseLength) 个字符"
        }
        if !normalizedConfirm.isEmpty && normalizedPassphrase != normalizedConfirm {
            return "两次输入的口令不一致"
        }
        return nil
    }

    private var canStartExport: Bool {
        normalizedPassphrase.count >= BackupContainer.minPassphraseLength
            && normalizedPassphrase == normalizedConfirm
            && spec.refusal == nil
    }

    var body: some View {
        let footerHasCancel = spec.hasCancel
        CCSheet("导出账号备份", closeDisabled: spec.isWorking, closeBindsEscape: !footerHasCancel, dismissDisabled: spec.isWorking,
                bodySpacing: 12, onClose: { model.sheet = nil }) {
            content
        } footer: {
            footer
        }
        .onDisappear {
            activeTask?.cancel()
            activeTask = nil
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .form:
            Text(model.interfaceFormat("账号：%@（%@）", arguments: [String(describing: (rt.config.displayName)), String(describing: (rt.id.rawValue))]))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Palette.ink)

            NoteBox(tone: .neutral, text: Self.browserPauseNote)

            if let nodeNote = spec.nodeNote {
                NoteBox(tone: .neutral, text: nodeNote)
            }

            if let refusal = spec.refusal {
                NoteBox(tone: .amber, text: refusal)
            }

            CCFormField("加密口令") {
                CCTextField(text: $passphrase, placeholder: "至少 \(BackupContainer.minPassphraseLength) 个字符",
                            style: .secure(reveal: $showPassphrase))
            } trailing: {
                Button(model.interfaceText("生成随机口令")) {
                    do {
                        let generated = try BackupContainer.generateRecoveryPassphrase()
                        passphrase = generated
                        confirmPassphrase = generated
                        showPassphrase = true
                        copiedPassphrase = false
                    } catch {
                        model.showToast("%@", arguments: [String(describing: (error))])
                    }
                }
                .buttonStyle(.ccLink)
            }

            CCFormField("确认口令") {
                CCTextField(text: $confirmPassphrase, placeholder: "再次输入以确认",
                            style: .secure(reveal: $showPassphrase, revealToggle: false), error: formError)
            } trailing: {
                if normalizedPassphrase.count >= BackupContainer.minPassphraseLength,
                   normalizedPassphrase == normalizedConfirm {
                    Button(model.interfaceText(copiedPassphrase ? "已复制口令" : "复制口令")) {
                        copiedPassphrase = BackupPassphraseClipboard.copy(normalizedPassphrase, to: .general)
                    }
                    .buttonStyle(.ccLink)
                }
            }

        case .working(let progress):
            Text(model.interfaceText(progress.label))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Palette.ink)
            WizardProgressBar(value: progress.fraction)

        case .failed(let message):
            ErrorNote(text: message)

        case .done(let url):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundStyle(Palette.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.interfaceText("备份导出成功")).bold().foregroundStyle(Palette.ink)
                    Text(url.lastPathComponent)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Palette.ink3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        switch phase {
        case .form:
            Spacer()
            Button(model.interfaceText("取消")) { model.sheet = nil }.buttonStyle(.cc).keyboardShortcut(.cancelAction)
            Button(model.interfaceText(spec.primaryTitle ?? "导出…")) { chooseDestinationAndExport() }
                .buttonStyle(.ccPrimary)
                .disabled(!canStartExport)
                .keyboardShortcut(.defaultAction)

        case .working:
            Spacer()
            Button(model.interfaceText("取消")) { cancelExport() }.buttonStyle(.cc).keyboardShortcut(.cancelAction)

        case .failed:
            Spacer()
            Button(model.interfaceText(spec.primaryTitle ?? "返回")) { phase = .form }.buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)

        case .done(let url):
            Button(model.interfaceText(spec.secondaryTitle ?? "在访达中显示")) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            .buttonStyle(.cc)
            Spacer()
            Button(model.interfaceText(spec.primaryTitle ?? "完成")) { model.sheet = nil }
                .buttonStyle(.ccPrimary)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func chooseDestinationAndExport() {
        guard canStartExport else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType(filenameExtension: "cchbackup") ?? .data]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        panel.nameFieldStringValue = "\(rt.id.rawValue)-\(formatter.string(from: Date())).cchbackup"
        panel.prompt = InterfaceTranslation.current("导出")
        PanelPresenter.present(panel, over: AppDelegate.shared?.window) { response in
            guard response == .OK, let url = panel.url else { return }
            startExport(to: url)
        }
    }

    private func startExport(to url: URL) {
        guard activeTask == nil, canStartExport else { return }
        let includeSecret = hasExportableSecret
        let secretPassphrase = normalizedPassphrase
        let store = model.store
        phase = .working(.init(stage: .preparingVM))
        activeTask = Task { @MainActor in
            defer { activeTask = nil }
            do {
                try await AccountBackupCoordinator.exportAccount(
                    host: rt,
                    store: store,
                    passphrase: secretPassphrase,
                    includeProxySecret: includeSecret,
                    destinationURL: url
                ) { progress in
                    if case .working = phase {
                        phase = .working(progress)
                    }
                }
                phase = .done(url)
            } catch is CancellationError {
                phase = .form
                model.showToast("已取消导出")
            } catch {
                phase = .failed("\(error)")
            }
        }
    }

    private func cancelExport() {
        activeTask?.cancel()
    }
}

// MARK: - 从备份恢复

@MainActor
struct RestoreBackupSheet {
    @ObservedObject var flow: RestoreFlow
    private var model: AppModel { flow.model }
    private var spec: RestoreSheetSpec { flow.spec }

    @ViewBuilder
    var content: some View {
        switch flow.phase {
        case .pickFile:
            HStack(spacing: 8) {
                Text(flow.selectedURL?.lastPathComponent ?? model.interfaceText("尚未选择 .cchbackup 备份文件"))
                    .font(.system(size: 12.5, design: flow.selectedURL == nil ? .default : .monospaced))
                    .foregroundStyle(flow.selectedURL == nil ? Palette.ink3 : Palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(model.interfaceText("选择文件…")) { chooseBackupFile() }.buttonStyle(.cc)
            }
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.controlSurface))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.5))

            CCFormField("备份口令") {
                CCTextField(text: $flow.passphrase, placeholder: "输入导出时设置的口令", style: .secure(reveal: $flow.showPassphrase))
            }

        case .inspecting(let progress), .restoring(_, let progress):
            Text(model.interfaceText(progress.label))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Palette.ink)
            WizardProgressBar(value: progress.fraction)

        case .preview(let inspected):
            previewContent(inspected)

        case .failed(let message, _), .createdIncomplete(_, let message):
            ErrorNote(text: message)

        case .ready(let id, _):
            let rt = model.runtime(id)
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundStyle(Palette.green)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.interfaceFormat("%@ 已恢复", arguments: [String(describing: (rt?.config.displayName ?? id.rawValue))])).bold().foregroundStyle(Palette.ink)
                    if let note = spec.browserNote {
                        Text(model.interfaceText(note)).font(.system(size: 12)).foregroundStyle(Palette.ink2)
                    }
                }
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func previewContent(_ inspected: AccountBackupCoordinator.InspectedBackup) -> some View {
        let m = inspected.manifest
        Text(model.interfaceFormat("备份于 %@ · cchouse %@", arguments: [model.interfaceText(Fmt.relative(inspected.createdAt)), inspected.sourceAppVersion]))
            .font(.system(size: 11.5))
            .foregroundStyle(Palette.ink2)

        CCFormField("账号名称") {
            CCTextField(text: $flow.displayName, placeholder: "账号名称", error: flow.nameError)
        }

        if let id = flow.accountID {
            Text(model.interfaceFormat("账号 ID：%@", arguments: [String(describing: (id.rawValue))]))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(Palette.ink2)
        }

        HStack(spacing: 6) {
            badge("Claude 登录态", included: m.contents.hasClaudeState)
            badge("浏览器登录态", included: m.contents.hasBrowserState)
            if inspected.restoresFixedNode, !inspected.hasProxySecret {
                badge("需重绑代理", included: false)
            }
        }

        if inspected.hasProxySecret {
            Text(model.interfaceText(flow.probeState.nodeLine(endpoint: inspected.endpointPreview)))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.ink)
                .textSelection(.enabled)
            if let name = flow.duplicateAccountName {
                NoteBox(tone: .amber, text: NodeSheetSpec.duplicateNote(name))
            }
            if flow.probeState.failed {
                NoteBox(tone: .amber, text: RestoreSheetSpec.failedNodeNote)
            }
        }

        if m.account.network == .hostDirect, !inspected.restoresFixedNode {
            Toggle(model.interfaceText("恢复为本机网络（多个账号共用这台 Mac 的 IP；不勾选则先离线恢复）"), isOn: $flow.allowHostDirect)
                .toggleStyle(.checkbox)
                .controlSize(.small)
        }

        if let srcMajor = m.source.chromiumMajor,
           let dstMajor = model.localChromiumMajor,
           m.contents.hasBrowserState,
           dstMajor < srcMajor {
            NoteBox(
                tone: .red,
                text: "当前运行环境的 Chromium（\(dstMajor)）低于备份来源（\(srcMajor)），禁止降级导入浏览器配置。"
            )
            if m.contents.hasClaudeState {
                Toggle(model.interfaceText("仅恢复 Claude 登录态与配置（跳过浏览器）"), isOn: $flow.claudeOnlyOverride)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
            }
        }

        if !m.account.sharedFolderNames.isEmpty {
            Text(model.interfaceFormat("原共享项目文件夹：%@（恢复后可按需重新添加）", arguments: [String(describing: (m.account.sharedFolderNames.joined(separator: "、")))]))
                .font(.system(size: 11.5))
                .foregroundStyle(Palette.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func badge(_ title: String, included: Bool) -> some View {
        Text(model.interfaceText(title))
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(included ? Palette.greenText : Palette.ink3)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(included ? Palette.green.opacity(0.12) : Palette.pillSurface))
    }

    @ViewBuilder
    var footer: some View {
        switch flow.phase {
        case .pickFile:
            Spacer()
            Button(model.interfaceText("取消")) { model.sheet = nil }.buttonStyle(.cc).keyboardShortcut(.cancelAction)
            Button(model.interfaceText(spec.primaryTitle ?? "继续")) { flow.inspectSelected() }
                .buttonStyle(.ccPrimary)
                .disabled(!flow.canInspect)
                .keyboardShortcut(.defaultAction)

        case .inspecting, .restoring:
            Spacer()
            Button(model.interfaceText("取消")) { flow.cancelActive() }.buttonStyle(.cc).keyboardShortcut(.cancelAction)

        case .preview(let inspected):
            Button(model.interfaceText(spec.secondaryTitle ?? "返回")) { flow.reselectFile(inspected) }
            .buttonStyle(.cc)
            Spacer()
            Button(model.interfaceText(spec.primaryTitle ?? "恢复")) { flow.startRestore(inspected) }
                .buttonStyle(.ccPrimary)
                .disabled(!flow.canRestore(inspected))
                .keyboardShortcut(.defaultAction)

        case .failed(_, let inspected):
            Spacer()
            Button(model.interfaceText(spec.primaryTitle ?? "返回")) { flow.returnFromFailure(inspected) }
                .buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)

        case .createdIncomplete(let id, _):
            Spacer()
            Button(model.interfaceText(spec.primaryTitle ?? "前往账号")) { finish(id) }
                .buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)

        case .ready(let id, _):
            Spacer()
            if let secondary = spec.secondaryTitle {
                Button(model.interfaceText(secondary)) { finish(id) }.buttonStyle(.cc)
            }
            Button(model.interfaceText(spec.primaryTitle ?? "完成")) {
                if let rt = model.runtime(id), NodeWizard.needsBinding(rt) {
                    model.selectedID = id
                    model.tab = .overview
                    model.sheet = .replaceNode(rt)
                } else {
                    finish(id)
                    model.setTab(.browser)
                }
            }
            .buttonStyle(.ccPrimary)
            .keyboardShortcut(.defaultAction)
        }
    }

    private func finish(_ id: AccountID) {
        model.selectedID = id
        model.tab = .overview
        model.sheet = nil
    }

    private func chooseBackupFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "cchbackup") ?? .data]
        panel.prompt = InterfaceTranslation.current("选择")
        PanelPresenter.present(panel, over: AppDelegate.shared?.window) { response in
            guard response == .OK, let url = panel.url else { return }
            flow.selectedURL = url
        }
    }
}

@MainActor
final class RestoreFlow: ObservableObject {
    typealias InspectedBackup = AccountBackupCoordinator.InspectedBackup
    typealias ProbeNode = (InspectedBackup, AccountStore) async throws -> AccountConfig.Probe?

    enum Phase {
        case pickFile
        case inspecting(AccountBackupCoordinator.RestoreProgress)
        case preview(InspectedBackup)
        case restoring(InspectedBackup, AccountBackupCoordinator.RestoreProgress)
        case failed(String, InspectedBackup?)
        /// The account exists, so another restore from the same backup would duplicate it.
        case createdIncomplete(AccountID, String)
        case ready(AccountID, restoredBrowser: Bool)
    }

    enum ProbeState {
        case idle, checking, passed(AccountConfig.Probe), failed(String)

        var probe: AccountConfig.Probe? {
            if case .passed(let probe) = self { return probe }
            return nil
        }

        var failed: Bool {
            if case .failed = self { return true }
            return false
        }

        func nodeLine(endpoint: String?) -> String {
            let node = endpoint ?? "备份代理"
            switch self {
            case .idle: return node
            case .checking: return "\(node) · 检测中…"
            case .passed(let probe):
                return [node, probe.location, "\(probe.latencyMs)ms"]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
            case .failed(let reason): return "\(node) · \(reason)"
            }
        }
    }

    unowned let model: AppModel
    @Published var selectedURL: URL?
    @Published var passphrase = ""
    @Published var showPassphrase = false
    @Published var displayName = ""
    @Published var allowHostDirect = false
    @Published var claudeOnlyOverride = false
    @Published private(set) var phase: Phase
    @Published private(set) var probeState: ProbeState

    private let probeNode: ProbeNode
    private var activeTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var isDismissed = false

    init(model: AppModel, phase: Phase = .pickFile, probeState: ProbeState = .idle,
         probeNode: @escaping ProbeNode = AccountBackupCoordinator.probeRestoreNode) {
        self.model = model
        self.phase = phase
        self.probeState = probeState
        self.probeNode = probeNode
    }

    var skipBackupNode: Bool { probeState.failed }

    var spec: RestoreSheetSpec {
        let pending: Bool
        if case .ready(let id, _) = phase, let rt = model.runtime(id) { pending = NodeWizard.needsBinding(rt) }
        else { pending = false }
        return .derive(phase: phase, pendingNode: pending)
    }

    var canInspect: Bool { selectedURL != nil && !passphrase.isEmpty && model.canCreateAccount }
    private var existingNames: [String] { model.runtimes.map(\.config.displayName) }
    private var trimmedName: String { displayName.trimmingCharacters(in: .whitespacesAndNewlines) }
    var nameError: String? { NodeWizard.nameError(typed: displayName, existing: existingNames) }
    var accountID: AccountID? {
        guard !trimmedName.isEmpty, nameError == nil else { return nil }
        return AccountID.make(forDisplayName: trimmedName, taken: model.store.takenAccountIDs)
    }

    var duplicateAccountName: String? {
        guard !skipBackupNode, let probe = probeState.probe else { return nil }
        return AccountBackupCoordinator.duplicateExitIP(probe.ip, in: model.runtimes)?.config.displayName
    }

    func canRestore(_ inspected: InspectedBackup) -> Bool {
        guard !trimmedName.isEmpty, nameError == nil, model.canCreateAccount else { return false }
        if inspected.hasProxySecret, case .checking = probeState, !skipBackupNode { return false }
        if inspected.manifest.contents.hasBrowserState,
           let source = inspected.manifest.source.chromiumMajor,
           let target = model.localChromiumMajor, target < source {
            return inspected.manifest.contents.hasClaudeState && claudeOnlyOverride
        }
        return true
    }

    func inspectSelected() {
        guard activeTask == nil, canInspect, let url = selectedURL else { return }
        let inputPassphrase = passphrase
        let store = model.store
        phase = .inspecting(.init(stage: .decrypting(completedBytes: 0, totalBytes: 0)))
        activeTask = Task {
            defer { activeTask = nil }
            do {
                let inspected = try await AccountBackupCoordinator.inspectBackup(
                    archiveURL: url, passphrase: inputPassphrase, store: store
                ) { [self] progress in
                    if !isDismissed { phase = .inspecting(progress) }
                }
                guard !Task.isCancelled else {
                    inspected.cleanup()
                    if !isDismissed { phase = .pickFile }
                    return
                }
                preparePreview(inspected)
            } catch is CancellationError {
                if !isDismissed { phase = .pickFile }
            } catch {
                if !isDismissed { phase = .failed("\(error)", nil) }
            }
        }
    }

    func preparePreview(_ inspected: InspectedBackup) {
        displayName = AccountBackupCoordinator.suggestedDisplayName(
            from: inspected.manifest.account.displayName, existing: existingNames
        )
        allowHostDirect = false
        claudeOnlyOverride = false
        showPreview(inspected)
    }

    func reselectFile(_ inspected: InspectedBackup) {
        cancelProbe()
        inspected.cleanup()
        probeState = .idle
        phase = .pickFile
    }

    func returnFromFailure(_ inspected: InspectedBackup?) {
        if let inspected { showPreview(inspected) }
        else { phase = .pickFile }
    }

    private func showPreview(_ inspected: InspectedBackup) {
        phase = .preview(inspected)
        guard inspected.hasProxySecret, case .idle = probeState else { return }
        probeState = .checking
        let store = model.store
        let probeNode = self.probeNode
        probeTask = Task(priority: .userInitiated) { [weak self] in
            let outcome: ProbeState
            do {
                if let probe = try await probeNode(inspected, store) { outcome = .passed(probe) }
                else { outcome = .failed("无法检测代理") }
            } catch let failure as NodeProbeRunner.Failure {
                let reason = failure.label == "失败" ? "\(failure.step.title)未通过" : failure.label
                outcome = .failed("检测失败：\(reason)")
            } catch {
                // Use fixed labels for errors outside the runner. A parser error can contain backup data.
                outcome = .failed("代理配置无法检测")
            }
            guard !Task.isCancelled, let self else { return }
            self.probeState = outcome
            self.probeTask = nil
        }
    }

    func startRestore(_ inspected: InspectedBackup) {
        guard activeTask == nil, canRestore(inspected), let id = accountID else { return }
        let opts = AccountBackupCoordinator.RestoreOptions(
            displayName: trimmedName, targetID: id, allowHostDirect: allowHostDirect,
            restoreBrowserState: inspected.browserArchiveURL != nil && !claudeOnlyOverride
        )
        let skipNode = skipBackupNode
        let probe = probeState.probe
        let store = model.store
        let targetMajor = model.localChromiumMajor
        cancelProbe()
        phase = .restoring(inspected, .init(stage: .creatingAccount))
        activeTask = Task {
            defer {
                if isDismissed { inspected.cleanup() }
                activeTask = nil
            }
            do {
                let config = try await AccountBackupCoordinator.restoreAccount(
                    inspected: inspected, options: opts, store: store, skipBackupNode: skipNode, probe: probe,
                    targetBaseChromiumMajor: targetMajor, makeRuntime: { [model] config in model.added(config) },
                    onProgress: { [self] progress in
                        if !isDismissed { phase = .restoring(inspected, progress) }
                    }
                )
                if !isDismissed { phase = .ready(config.id, restoredBrowser: opts.restoreBrowserState) }
            } catch {
                switch AccountBackupCoordinator.restoreFailureDisposition(for: error) {
                case .retry(nil):
                    guard !isDismissed else { return }
                    showPreview(inspected)
                    model.showToast("已取消恢复")
                case .retry(let message?):
                    if !isDismissed { phase = .failed(message, inspected) }
                case .accountCreated(let id, let message):
                    model.selectedID = id
                    model.tab = .overview
                    if !isDismissed { phase = .createdIncomplete(id, message) }
                }
            }
        }
    }

    func cancelActive() { activeTask?.cancel() }

    private func cancelProbe() {
        probeTask?.cancel()
        probeTask = nil
        if case .checking = probeState { probeState = .idle }
    }

    func dismiss() {
        isDismissed = true
        cancelProbe()
        cancelActive()
        switch phase {
        case .preview(let inspected), .failed(_, let inspected?):
            inspected.cleanup()
        default:
            break
        }
    }
}

extension AccountBackupCoordinator.InspectedBackup {
    var restoresFixedNode: Bool {
        AccountBackupCoordinator.resolveRestoreNetwork(manifest: manifest, allowHostDirect: false) == .fixedNode
    }

    var backupDetails: String { "备份于 \(Fmt.relative(createdAt)) · cchouse \(sourceAppVersion)" }
}

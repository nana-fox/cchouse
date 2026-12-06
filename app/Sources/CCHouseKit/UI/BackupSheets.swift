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
    @State private var includeProxySecret = true
    @State private var phase: Phase = .form
    @State private var activeTask: Task<Void, Never>?

    private var hasExportableSecret: Bool {
        rt.config.network == .fixedNode && rt.config.proxy?.isPendingBinding != true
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
            && rt.lifecycleRefusal == nil
            && rt.vmState != .stopping
    }

    private var isWorking: Bool {
        if case .working = phase { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("导出账号备份")
                    .font(.system(size: 16, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(Palette.ink)
                Spacer()
                Button {
                    if isWorking { cancelExport() } else { model.sheet = nil }
                } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(IconButtonStyle())
                .disabled(isWorking)
            }
            .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 12)

            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .font(.system(size: 13)).foregroundStyle(Palette.ink2)
            .padding(.horizontal, 22).padding(.top, 4).padding(.bottom, 18)

            Spacer(minLength: 0)

            HStack {
                footer
            }
            .frame(minHeight: 28)
            .padding(.horizontal, 22).padding(.vertical, 12)
            .background(Color(hex: 0xF8F9FB))
            .overlay(alignment: .top) { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
        }
        .frame(width: 456)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.white)
        .interactiveDismissDisabled(isWorking)
        .fittedSheet()
        .onDisappear {
            activeTask?.cancel()
            activeTask = nil
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .form:
            Text("账号：\(rt.config.displayName)（\(rt.id.rawValue)）")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Palette.ink)

            NoteBox(tone: .neutral, text: "备份仅包含登录态、账号配置与可选节点凭据。导出期间会短时暂停内置浏览器。")

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("加密口令").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.ink2)
                    Spacer()
                    Button(showPassphrase ? "隐藏" : "显示") {
                        showPassphrase.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Palette.ink3)
                    Button("生成随机口令") {
                        do {
                            let generated = try BackupContainer.generateRecoveryPassphrase()
                            passphrase = generated
                            confirmPassphrase = generated
                            showPassphrase = true
                            copiedPassphrase = false
                        } catch {
                            model.showToast("\(error)")
                        }
                    }
                    .buttonStyle(.ccGhost)
                }
                passphraseInput(placeholder: "至少 \(BackupContainer.minPassphraseLength) 个字符", text: $passphrase)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("确认口令").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.ink2)
                    Spacer()
                    if normalizedPassphrase.count >= BackupContainer.minPassphraseLength,
                       normalizedPassphrase == normalizedConfirm {
                        Button(copiedPassphrase ? "已复制口令" : "复制口令") {
                            copiedPassphrase = BackupPassphraseClipboard.copy(normalizedPassphrase, to: .general)
                        }
                        .buttonStyle(.ccGhost)
                    }
                }
                passphraseInput(placeholder: "再次输入以确认", text: $confirmPassphrase)
            }

            if hasExportableSecret {
                Toggle("包含代理节点凭据（推荐；请妥善保管备份文件与口令）", isOn: $includeProxySecret)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
            }

            if rt.vmState == .running {
                NoteBox(tone: .amber, text: "若导出后原环境仍继续运行或在其他电脑同时恢复登录，同一会话可能被服务端风控或挤下线。")
            }

            if let formError {
                Text(formError).font(.system(size: 12)).foregroundStyle(Palette.red)
            }

        case .working(let progress):
            Text(progress.label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Palette.ink)
            WizardProgressBar(value: progress.fraction)

        case .failed(let message):
            ErrorNote(text: message)

        case .done(let url):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundStyle(Palette.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("备份导出成功").bold().foregroundStyle(Palette.ink)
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
            Button("取消") { model.sheet = nil }.buttonStyle(.cc)
            Button("导出…") { chooseDestinationAndExport() }
                .buttonStyle(.ccPrimary)
                .disabled(!canStartExport)
                .keyboardShortcut(.defaultAction)

        case .working:
            Spacer()
            Button("取消") { cancelExport() }.buttonStyle(.cc)

        case .failed:
            Spacer()
            Button("返回") { phase = .form }.buttonStyle(.ccPrimary)

        case .done(let url):
            Button("在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            .buttonStyle(.cc)
            Spacer()
            Button("完成") { model.sheet = nil }
                .buttonStyle(.ccPrimary)
                .keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder
    private func passphraseInput(placeholder: String, text: Binding<String>) -> some View {
        Group {
            if showPassphrase {
                TextField(placeholder, text: text)
            } else {
                SecureField(placeholder, text: text)
            }
        }
        .textFieldStyle(.plain)
        .font(.system(size: 12.5, design: .monospaced))
        .padding(.horizontal, 11).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline2, lineWidth: 0.5))
    }

    private func chooseDestinationAndExport() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType(filenameExtension: "cchbackup") ?? .data]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        panel.nameFieldStringValue = "\(rt.id.rawValue)-\(formatter.string(from: Date())).cchbackup"
        panel.prompt = "导出"
        PanelPresenter.present(panel, over: AppDelegate.shared?.window) { response in
            guard response == .OK, let url = panel.url else { return }
            startExport(to: url)
        }
    }

    private func startExport(to url: URL) {
        guard activeTask == nil else { return }
        let includeSecret = hasExportableSecret && includeProxySecret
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
                model.showToast("已导出 \(url.lastPathComponent)")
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

struct RestoreBackupSheet: View {
    @EnvironmentObject var model: AppModel

    enum Phase {
        case pickFile
        case inspecting(AccountBackupCoordinator.RestoreProgress)
        case preview(AccountBackupCoordinator.InspectedBackup)
        case restoring(AccountBackupCoordinator.InspectedBackup, AccountBackupCoordinator.RestoreProgress)
        case failed(String, AccountBackupCoordinator.InspectedBackup?)
        /// The account exists but its login state was not restored; no way back to another restore.
        case createdIncomplete(AccountID, String)
        case ready(AccountID)
    }

    @State private var selectedURL: URL?
    @State private var passphrase = ""
    @State private var displayName = ""
    @State private var targetIDText = ""
    @State private var allowHostDirect = false
    @State private var claudeOnlyOverride = false
    @State private var phase: Phase = .pickFile
    @State private var activeTask: Task<Void, Never>?

    private var isWorking: Bool {
        switch phase {
        case .inspecting, .restoring: return true
        default: return false
        }
    }

    private var activeInspected: AccountBackupCoordinator.InspectedBackup? {
        switch phase {
        case .preview(let inspected), .restoring(let inspected, _), .failed(_, let inspected?):
            return inspected
        default:
            return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("从备份恢复账号")
                    .font(.system(size: 16, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(Palette.ink)
                Spacer()
                Button {
                    if isWorking { cancelActive() } else { closeSheet() }
                } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(IconButtonStyle())
                .disabled(isWorking)
            }
            .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 12)

            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .font(.system(size: 13)).foregroundStyle(Palette.ink2)
            .padding(.horizontal, 22).padding(.top, 4).padding(.bottom, 18)

            Spacer(minLength: 0)

            HStack {
                footer
            }
            .frame(minHeight: 28)
            .padding(.horizontal, 22).padding(.vertical, 12)
            .background(Color(hex: 0xF8F9FB))
            .overlay(alignment: .top) { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
        }
        .frame(width: 456)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.white)
        .interactiveDismissDisabled(isWorking)
        .fittedSheet()
        .onDisappear {
            activeTask?.cancel()
            activeTask = nil
            activeInspected?.cleanup()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .pickFile:
            HStack(spacing: 8) {
                Text(selectedURL?.lastPathComponent ?? "尚未选择 .cchbackup 备份文件")
                    .font(.system(size: 12.5, design: selectedURL == nil ? .default : .monospaced))
                    .foregroundStyle(selectedURL == nil ? Palette.ink3 : Palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("选择文件…") { chooseBackupFile() }.buttonStyle(.cc)
            }
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: 0xF7F8FA)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 5) {
                Text("备份口令").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.ink2)
                SecureField("输入导出时设置的口令", text: $passphrase)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: .monospaced))
                    .padding(.horizontal, 11).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline2, lineWidth: 0.5))
            }

        case .inspecting(let progress), .restoring(_, let progress):
            Text(progress.label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Palette.ink)
            WizardProgressBar(value: progress.fraction)

        case .preview(let inspected):
            previewContent(inspected)

        case .failed(let message, _), .createdIncomplete(_, let message):
            ErrorNote(text: message)

        case .ready(let id):
            let rt = model.runtime(id)
            let needsBinding = rt?.config.proxy?.isPendingBinding == true
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundStyle(Palette.green)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(rt?.config.displayName ?? id.rawValue) 已恢复").bold().foregroundStyle(Palette.ink)
                    if needsBinding {
                        Text("此账号以固定节点锁定创建，请先在概览卡片点击「更换」绑定节点。")
                            .font(.system(size: 12)).foregroundStyle(Palette.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func previewContent(_ inspected: AccountBackupCoordinator.InspectedBackup) -> some View {
        let m = inspected.manifest
        VStack(alignment: .leading, spacing: 5) {
            Text("账号名称").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.ink2)
            TextField("账号名称", text: $displayName)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, 11).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline2, lineWidth: 0.5))
            if let err = previewNameError {
                Text(err).font(.system(size: 11.5)).foregroundStyle(Palette.red)
            }
        }

        VStack(alignment: .leading, spacing: 5) {
            Text("账号 ID").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.ink2)
            TextField("小写字母、数字或连字符", text: $targetIDText)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: .monospaced))
                .padding(.horizontal, 11).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline2, lineWidth: 0.5))
            if let err = previewIDError {
                Text(err).font(.system(size: 11.5)).foregroundStyle(Palette.red)
            }
        }

        HStack(spacing: 6) {
            badge("Claude 登录态", included: m.contents.hasClaudeState)
            badge("浏览器登录态", included: m.contents.hasBrowserState)
            if m.account.network == .fixedNode {
                badge(m.contents.hasProxySecret ? "含节点凭据" : "需重绑节点", included: m.contents.hasProxySecret)
            }
        }

        if m.account.network == .hostDirect {
            Toggle("恢复为本机网络（出口 IP 不隔离；不勾选则先以离线恢复）", isOn: $allowHostDirect)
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
                Toggle("仅恢复 Claude 登录态与配置（跳过浏览器）", isOn: $claudeOnlyOverride)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
            }
        }

        if !m.account.sharedFolderNames.isEmpty {
            Text("原共有项目文件夹：\(m.account.sharedFolderNames.joined(separator: "、"))（恢复后可按需重新添加）")
                .font(.system(size: 11.5))
                .foregroundStyle(Palette.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func badge(_ title: String, included: Bool) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(included ? Color(hex: 0x15803D) : Palette.ink3)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(included ? Palette.green.opacity(0.10) : Color(hex: 0xF1F5F9)))
    }

    @ViewBuilder
    private var footer: some View {
        switch phase {
        case .pickFile:
            Spacer()
            Button("取消") { closeSheet() }.buttonStyle(.cc)
            Button("解析备份") { inspectSelected() }
                .buttonStyle(.ccPrimary)
                .disabled(selectedURL == nil || passphrase.isEmpty || !model.canCreateAccount)
                .keyboardShortcut(.defaultAction)

        case .inspecting, .restoring:
            Spacer()
            Button("取消") { cancelActive() }.buttonStyle(.cc)

        case .preview(let inspected):
            Button("返回") {
                inspected.cleanup()
                phase = .pickFile
            }
            .buttonStyle(.cc)
            Spacer()
            Button("恢复账号") { startRestore(inspected) }
                .buttonStyle(.ccPrimary)
                .disabled(!canRestore(inspected))
                .keyboardShortcut(.defaultAction)

        case .failed(_, let inspected):
            Spacer()
            if let inspected {
                Button("返回") { phase = .preview(inspected) }.buttonStyle(.ccPrimary)
            } else {
                Button("返回") { phase = .pickFile }.buttonStyle(.ccPrimary)
            }

        case .createdIncomplete(let id, _):
            Spacer()
            Button("前往账号") {
                model.selectedID = id
                model.tab = .overview
                model.sheet = nil
            }
            .buttonStyle(.ccPrimary)
            .keyboardShortcut(.defaultAction)

        case .ready(let id):
            Spacer()
            Button("完成") {
                model.selectedID = id
                model.tab = .overview
                model.sheet = nil
            }
            .buttonStyle(.ccPrimary)
            .keyboardShortcut(.defaultAction)
        }
    }

    private var previewNameError: String? {
        NodeWizard.nameError(typed: displayName, existing: model.runtimes.map(\.config.displayName))
    }

    private var trimmedTargetID: String {
        targetIDText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var previewIDError: String? {
        guard let id = AccountID(trimmedTargetID) else {
            return "账号 ID 需以小写字母或数字开头，仅含小写字母、数字和连字符"
        }
        if model.store.takenAccountIDs.contains(id.rawValue) {
            return "账号 ID「\(id.rawValue)」已存在"
        }
        return nil
    }

    private func isChromiumDowngrade(_ inspected: AccountBackupCoordinator.InspectedBackup) -> Bool {
        guard inspected.manifest.contents.hasBrowserState,
              let srcMajor = inspected.manifest.source.chromiumMajor,
              let dstMajor = model.localChromiumMajor else {
            return false
        }
        return dstMajor < srcMajor
    }

    private func canRestore(_ inspected: AccountBackupCoordinator.InspectedBackup) -> Bool {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, previewNameError == nil, previewIDError == nil, model.canCreateAccount else {
            return false
        }
        if isChromiumDowngrade(inspected) {
            return inspected.manifest.contents.hasClaudeState && claudeOnlyOverride
        }
        return true
    }

    private func chooseBackupFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "cchbackup") ?? .data]
        panel.prompt = "选择"
        PanelPresenter.present(panel, over: AppDelegate.shared?.window) { response in
            guard response == .OK, let url = panel.url else { return }
            selectedURL = url
        }
    }

    private func inspectSelected() {
        guard activeTask == nil, let url = selectedURL else { return }
        let inputPassphrase = passphrase
        let store = model.store
        phase = .inspecting(.init(stage: .decrypting(completedBytes: 0, totalBytes: 0)))
        activeTask = Task { @MainActor in
            defer { activeTask = nil }
            do {
                let inspected = try await AccountBackupCoordinator.inspectBackup(
                    archiveURL: url,
                    passphrase: inputPassphrase,
                    store: store
                ) { progress in
                    if case .inspecting = phase {
                        phase = .inspecting(progress)
                    }
                }
                guard !Task.isCancelled else {
                    // The sheet went away (or the user cancelled) while decryption finished.
                    inspected.cleanup()
                    phase = .pickFile
                    return
                }
                let existingNames = model.runtimes.map(\.config.displayName)
                displayName = AccountBackupCoordinator.suggestedDisplayName(
                    from: inspected.manifest.account.displayName,
                    existing: existingNames
                )
                let suggestedID = AccountBackupCoordinator.suggestedRestoreID(
                    from: inspected.manifest.account.suggestedID,
                    taken: store.takenAccountIDs
                )
                targetIDText = suggestedID.rawValue
                allowHostDirect = false
                claudeOnlyOverride = false
                phase = .preview(inspected)
            } catch is CancellationError {
                phase = .pickFile
            } catch {
                phase = .failed("\(error)", nil)
            }
        }
    }

    private func startRestore(_ inspected: AccountBackupCoordinator.InspectedBackup) {
        guard activeTask == nil, let id = AccountID(trimmedTargetID) else { return }
        let opts = AccountBackupCoordinator.RestoreOptions(
            displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
            targetID: id,
            allowHostDirect: allowHostDirect,
            restoreBrowserState: inspected.manifest.contents.hasBrowserState && !claudeOnlyOverride
        )
        let store = model.store
        let targetMajor = model.localChromiumMajor
        phase = .restoring(inspected, .init(stage: .creatingAccount))
        activeTask = Task { @MainActor in
            defer { activeTask = nil }
            do {
                let config = try await AccountBackupCoordinator.restoreAccount(
                    inspected: inspected,
                    options: opts,
                    store: store,
                    targetBaseChromiumMajor: targetMajor,
                    makeRuntime: { config in
                        model.added(config)
                    },
                    onProgress: { progress in
                        if case .restoring(let item, _) = phase {
                            phase = .restoring(item, progress)
                        }
                    }
                )
                phase = .ready(config.id)
                model.showToast("已恢复 \(config.displayName)")
            } catch {
                switch AccountBackupCoordinator.restoreFailureDisposition(for: error) {
                case .retry(nil):
                    phase = .preview(inspected)
                    model.showToast("已取消恢复")
                case .retry(let message?):
                    phase = .failed(message, inspected)
                case .accountCreated(let id, let message):
                    model.selectedID = id
                    phase = .createdIncomplete(id, message)
                }
            }
        }
    }

    private func cancelActive() {
        activeTask?.cancel()
    }

    private func closeSheet() {
        activeInspected?.cleanup()
        model.sheet = nil
    }
}

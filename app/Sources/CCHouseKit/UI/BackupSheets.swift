import AppKit
import CCHCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 导出备份

/// Revokes one link and clears its local record. The identity is fixed when the revocation starts, so a
/// late response or a retry can never touch a newer link or a recreated account.
struct BackupLinkRevocation: Equatable {
    static let recordUnreadable = "无法读取本机的链接记录，链接尚未撤销，请稍后再试。"
    static let recordChanged = "本机的链接记录已有变化，没有撤销任何链接。"
    static let cleanupFailed = "本机的链接记录未能清理，请点「重试清理」。"

    let accountID: AccountID
    let machineIDB64: String
    let linkID: String

    enum Outcome: Equatable {
        /// The server confirmed the link can no longer be claimed.
        case ended(notice: String, localCleared: Bool)
        /// Not confirmed: the local record is left alone.
        case failed(String)
    }

    /// `snapshot`: the settled record the user confirmed for a link from an earlier sheet. Nothing is sent
    /// once the stored record differs from it, or the account was recreated and the record is a leftover.
    func run(revokeToken: String, snapshot: BackupLinkRecord? = nil, client: BackupLinkClient, store: AccountStore) async -> Outcome {
        let notice: String
        do {
            if let snapshot {
                guard let isCurrent = try? store.isCurrentBackupLinkRecord(snapshot, for: accountID) else {
                    return .failed(Self.recordUnreadable)
                }
                guard isCurrent else { return .failed(Self.recordChanged) }
            } else {
                _ = try await client.reconcilePendingActivationIfNeeded(
                    accountID: accountID,
                    accountMachineIDB64: machineIDB64,
                    store: store
                )
            }
            let outcome = try await client.revokeLink(linkID: linkID, revokeToken: revokeToken)
            notice = outcome == .revoked ? "链接已撤销。" : "链接已过期或已失效。"
        } catch let err as BackupLinkError where err == .revokeUsed {
            notice = err.userMessage
        } catch let err as BackupLinkError where err == .uploadInterrupted {
            // Reconciliation refuses an unreadable record before any request is sent.
            return .failed(Self.recordUnreadable)
        } catch let err as BackupLinkError {
            return .failed(err.userMessage)
        } catch {
            return .failed(BackupLinkError.revokeFailed(category: "unreachable").userMessage)
        }
        return .ended(notice: notice, localCleared: clearLocal(store: store))
    }

    /// Local only, safe to repeat. False means the record could not be read or written and is still there.
    func clearLocal(store: AccountStore) -> Bool {
        do {
            try store.clearRevokedBackupLink(linkID, for: accountID, expectedMachineIDB64: machineIDB64)
            return true
        } catch {
            NSLog("cchouse: revoked backup link cleanup failed")
            return false
        }
    }
}

struct ExportBackupSheet: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    enum Phase: Equatable {
        case form
        case working(AccountBackupCoordinator.ExportProgress, isLink: Bool = false)
        case failed(String)
        case done(URL, randomPassword: String? = nil)
        case linkCreated(BackupLinkReceipt, randomPassword: String?, revokeNotice: String? = nil, isRevoked: Bool = false)
    }

    @State private var passphrase = ""
    @State private var confirmPassphrase = ""
    @State private var isRandomPassword = false
    @State private var showPassphrase = false
    @State private var passphraseCopyID = UUID()
    @State private var passphraseError: String?
    @State private var revokeError: String?
    @State private var isRevoking = false
    /// Set while a link is dead on the server but its local record could not be cleared.
    @State private var pendingCleanup: BackupLinkRevocation?
    /// The unexpired link an earlier sheet left on record, as read when the form appeared.
    @State private var previousLink: BackupLinkRecord?
    @State private var confirmsPreviousRevoke = false
    @State private var previousLinkNotice: String?
    @State private var phase: Phase
    @State private var activeTask: Task<Void, Never>?

    private let linkClient: BackupLinkClient
    private let passwordPasteboard: NSPasteboard?

    /// `previewPhase` / `previewCleanup`: offscreen snapshots (UXSnapshotTests) start on a later page.
    init(rt: AccountRuntime, previewPhase: Phase? = nil, previewCleanup: BackupLinkRevocation? = nil,
         linkClient: BackupLinkClient = BackupLinkClient(), passwordPasteboard: NSPasteboard? = nil) {
        self.passwordPasteboard = passwordPasteboard
        self.rt = rt
        self._phase = State(initialValue: previewPhase ?? .form)
        self._pendingCleanup = State(initialValue: previewCleanup)
        self.linkClient = linkClient
    }

    /// The form's standing note (docs/ux/README.md §8).
    static let exportNote = ExportSheetSpec.standardNote

    private var hasExportableSecret: Bool {
        ExportSheetSpec.includesNodeSecret(mode: rt.mode, needsBinding: NodeWizard.needsBinding(rt))
    }

    private var spec: ExportSheetSpec {
        .derive(phase: phase, mode: rt.mode, needsBinding: NodeWizard.needsBinding(rt),
                lifecycleRefusal: rt.lifecycleRefusal, stopping: rt.vmState == .stopping,
                externalSessions: rt.externalSessions)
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
            return "密码至少需要 \(BackupContainer.minPassphraseLength) 个字符"
        }
        if !normalizedConfirm.isEmpty && normalizedPassphrase != normalizedConfirm {
            return "两次输入的密码不一致"
        }
        return nil
    }

    private var canStartExport: Bool {
        normalizedPassphrase.count >= BackupContainer.minPassphraseLength
            && normalizedPassphrase == normalizedConfirm
            && refusal == nil
            && !isRevoking
    }

    private var desktopPresentation: AccountDesktopApps.Presentation {
        model.desktopPresentation(for: rt)
    }

    private var refusal: String? {
        let application = desktopPresentation
        return spec.refusal ?? DesktopAppUX.exportRefusal(
            runningVM: rt.vmState == .running, installed: application.installed != nil,
            active: application.knownActiveVersion != nil, canExit: application.canExit,
            hasControl: application.hasControl,
            stopUnverified: rt.desktopAppProjection.installed?.code == .stopUnverified ||
                model.desktopActions[ObjectIdentifier(rt)]?.failure == .stopUnverified,
            diskMismatch: application.diskMismatch,
            recordUnreadable: application.recordUnreadable
        )
    }

    var body: some View {
        let footer = self.footer
        CCSheet("导出环境备份", closeDisabled: spec.isWorking, closeBindsEscape: !footer.bindsEscape, dismissDisabled: spec.isWorking,
                bodySpacing: 12, onClose: { model.sheet = nil }) {
            content
        } footer: {
            footer
        }
        .onChange(of: spec.isWorking, initial: true) { model.sheetDismissDisabled = spec.isWorking }
        .onAppear { loadPreviousLink() }
        .onChange(of: phase == .form) { _, isForm in
            if isForm { loadPreviousLink() }
        }
        .onDisappear {
            activeTask?.cancel()
            activeTask = nil
        }
        .onChange(of: normalizedPassphrase) {
            passphraseCopyID = UUID()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .form:
            Text("环境：\(rt.config.displayName)")
                .font(.cc(.footnote, weight: .medium))
                .foregroundStyle(Palette.ink)

            NoteBox(tone: .neutral, text: spec.nodeNote ?? ExportSheetSpec.standardNote)

            if let warning = spec.sessionWarning {
                NoteBox(tone: .amber, text: warning)
            }
            if let refusal {
                NoteBox(tone: .amber, text: refusal)
            }

            CCFormField("加密密码") {
                CCTextField(text: Binding(
                    get: { passphrase },
                    set: { newValue in
                        if newValue != passphrase { isRandomPassword = false }
                        passphrase = newValue
                    }
                ), placeholder: "至少 \(BackupContainer.minPassphraseLength) 个字符",
                            style: .secure(reveal: $showPassphrase))
            } trailing: {
                Button("生成随机密码") {
                    do {
                        let generated = try BackupContainer.generateRecoveryPassphrase()
                        passphrase = generated
                        confirmPassphrase = generated
                        isRandomPassword = true
                        showPassphrase = true
                        passphraseError = nil
                    } catch {
                        passphraseError = UserErrorFormatter.prefixed("生成密码失败", error)
                    }
                }
                .buttonStyle(.ccLink)
            }

            CCFormField("确认密码") {
                CCTextField(text: $confirmPassphrase, placeholder: "再次输入以确认",
                            style: .secure(reveal: $showPassphrase, revealToggle: false), error: formError)
            } trailing: {
                if normalizedPassphrase.count >= BackupContainer.minPassphraseLength,
                   normalizedPassphrase == normalizedConfirm {
                    CCCopyLink(title: "复制密码", copiedTitle: "已复制密码") {
                        BackupPassphraseClipboard.copy(normalizedPassphrase, to: passwordPasteboard ?? .general)
                    }
                    .id(passphraseCopyID)
                }
            }
            if let passphraseError { ErrorNote(text: passphraseError) }
            previousLinkSection

        case .working(let progress, let isLink):
            Text(progress.label)
                .font(.cc(.body, weight: .medium))
                .foregroundStyle(Palette.ink)
            WizardProgressBar(value: progress.fraction)
            if isLink {
                Text(ExportSheetSpec.uploadingNote)
                    .font(.cc(.footnote))
                    .foregroundStyle(Palette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .failed(let message):
            ErrorNote(text: message)

        case .done(let url, let randomPassword):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").font(.cc(.status)).foregroundStyle(Palette.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("备份导出成功").bold().foregroundStyle(Palette.ink)
                    Text(url.lastPathComponent)
                        .font(.cc(.footnote, design: .monospaced))
                        .foregroundStyle(Palette.ink3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }

            if let randomPassword, let note = spec.passwordNote, let title = spec.extraTitle {
                HStack(spacing: 8) {
                    Text(note)
                        .font(.cc(.footnote))
                        .foregroundStyle(Palette.amber)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    CCCopyLink(title: title, copiedTitle: "已复制密码") {
                        BackupPassphraseClipboard.copy(randomPassword, to: passwordPasteboard ?? .general)
                    }
                }
            }

        case .linkCreated(let receipt, let randomPassword, let revokeNotice, let isRevoked):
            HStack(spacing: 8) {
                if isRevoked {
                    // Neutral: the link may also turn out expired or already used.
                    Image(systemName: "info.circle").font(.cc(.status)).foregroundStyle(Palette.ink3)
                    Text(revokeNotice ?? "链接已失效。").bold().foregroundStyle(Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Image(systemName: "checkmark.circle.fill").font(.cc(.status)).foregroundStyle(Palette.green)
                    Text("备份链接已生成").bold().foregroundStyle(Palette.ink)
                }
                Spacer()
            }

            // P0-2: Non-selectable text, copyable ONLY via button using BackupPassphraseClipboard private marker.
            CCFormField("链接") {
                nonSelectableValueBox(receipt.url, dimmed: isRevoked)
            } trailing: {
                if !isRevoked {
                    CCCopyLink(title: "复制", copiedTitle: "已复制") {
                        BackupPassphraseClipboard.copy(receipt.url, to: .general)
                    }
                }
            }

            if !isRevoked {
                Text("只能使用一次，\(Self.formatExpiryDate(receipt.expiresAt))前有效。")
                    .font(.cc(.footnote))
                    .foregroundStyle(Palette.ink3)
                    .fixedSize(horizontal: false, vertical: true)

                if let randomPassword {
                    CCFormField("备份密码") {
                        nonSelectableValueBox(randomPassword, dimmed: false)
                    } trailing: {
                        CCCopyLink(title: "复制", copiedTitle: "已复制") {
                            BackupPassphraseClipboard.copy(randomPassword, to: passwordPasteboard ?? .general)
                        }
                    }
                    Text(ExportSheetSpec.savePasswordNote)
                        .font(.cc(.footnote))
                        .foregroundStyle(Palette.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("在其他设备的 cchouse 中按 ⇧⌘R，或从菜单栏选择「环境 → 从备份恢复环境…」，粘贴链接并输入密码。")
                    .font(.cc(.footnote))
                    .foregroundStyle(Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let revokeError {
                ErrorNote(text: revokeError)
            }
            if pendingCleanup != nil {
                ErrorNote(text: BackupLinkRevocation.cleanupFailed, showCopy: false)
            }
        }
    }

    /// Recovery for a link whose local record outlived its sheet: the user revokes it again by hand.
    @ViewBuilder
    private var previousLinkSection: some View {
        if let pendingCleanup {
            CCFormField(ExportSheetSpec.previousLinkTitle) {
                ErrorNote(text: BackupLinkRevocation.cleanupFailed, showCopy: false)
            } trailing: {
                Button("重试清理") { retryLocalCleanup(pendingCleanup) }.buttonStyle(.ccLink)
            }
        } else if previousLink != nil {
            CCFormField(ExportSheetSpec.previousLinkTitle) {
                previousLinkText(confirmsPreviousRevoke
                    ? ExportSheetSpec.previousLinkConfirmation
                    : "本机还留有上次链接的记录，不再需要时可以撤销。")
            } trailing: {
                if confirmsPreviousRevoke {
                    Button(ExportSheetSpec.previousLinkKeep) { confirmsPreviousRevoke = false }
                        .buttonStyle(.ccLinkQuiet)
                        .disabled(isRevoking)
                    Button(ExportSheetSpec.previousLinkConfirm) { revokePreviousLink() }
                        .buttonStyle(.ccLink)
                        .disabled(isRevoking)
                } else {
                    Button(ExportSheetSpec.previousLinkRevoke) { confirmsPreviousRevoke = true }
                        .buttonStyle(.ccLink)
                }
            }
        }
        if let previousLinkNotice { previousLinkText(previousLinkNotice) }
        if let revokeError { ErrorNote(text: revokeError) }
    }

    private func previousLinkText(_ text: String) -> some View {
        Text(text)
            .font(.cc(.footnote))
            .foregroundStyle(Palette.ink3)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func nonSelectableValueBox(_ text: String, dimmed: Bool) -> some View {
        Text(text)
            .font(.cc(.footnote, design: .monospaced))
            .foregroundStyle(dimmed ? Palette.ink3 : Palette.ink)
            .strikethrough(dimmed)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Palette.controlSurface))
            .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
    }

    private var footer: CCSheetFooter {
        let cancel = CCSheetFooter.Action(title: "取消", cancels: true) { model.sheet = nil }
        switch phase {
        case .form:
            let form = spec
            return CCSheetFooter(
                secondary: cancel,
                extra: .init(title: form.extraTitle ?? "生成备份链接", symbol: "link", disabled: !canStartExport) {
                    startExportLink(from: form)
                },
                primary: .init(title: form.primaryTitle ?? "保存到本机…", disabled: !canStartExport) {
                    chooseDestinationAndExport(from: form)
                }
            )
        case .working:
            return CCSheetFooter(secondary: .init(title: "取消", cancels: true) { cancelExport() })
        case .failed:
            return CCSheetFooter(leading: .init(title: spec.secondaryTitle ?? "返回") { phase = .form },
                                 secondary: cancel)
        case .done(let url, _):
            return CCSheetFooter(leading: .init(title: spec.secondaryTitle ?? "在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }, primary: .init(title: spec.primaryTitle ?? "完成") { model.sheet = nil })
        case .linkCreated(let receipt, let randomPassword, _, let isRevoked):
            let leading: CCSheetFooter.Action
            if let pendingCleanup {
                leading = .init(title: "重试清理") { retryLocalCleanup(pendingCleanup) }
            } else {
                leading = .init(title: "撤销链接", disabled: isRevoked || isRevoking) {
                    revokeCurrentLink(receipt, randomPassword: randomPassword)
                }
            }
            return CCSheetFooter(
                leading: leading,
                primary: .init(title: spec.primaryTitle ?? "完成") { model.sheet = nil }
            )
        }
    }

    private func chooseDestinationAndExport(from form: ExportSheetSpec) {
        guard canStartExport else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType(filenameExtension: "cchbackup") ?? .data]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        panel.nameFieldStringValue = "\(rt.id.rawValue)-\(formatter.string(from: Date())).cchbackup"
        panel.prompt = "导出"
        PanelPresenter.present(panel, over: AppDelegate.shared?.window) { response in
            guard response == .OK, let url = panel.url else { return }
            startExport(to: url, from: form)
        }
    }

    private func startExport(to url: URL, from form: ExportSheetSpec) {
        guard activeTask == nil, canStartExport else { return }
        let includeSecret = hasExportableSecret
        let secretPassphrase = normalizedPassphrase
        let randomPw = isRandomPassword ? secretPassphrase : nil
        let store = model.store
        phase = .working(.init(stage: .preparingVM), isLink: false)
        activeTask = Task { @MainActor in
            defer { activeTask = nil }
            guard !form.needsSessionWarning(externalSessions: rt.externalSessions) else {
                phase = .form
                return
            }
            do {
                try await AccountBackupCoordinator.exportAccount(
                    host: rt,
                    store: store,
                    passphrase: secretPassphrase,
                    includeProxySecret: includeSecret,
                    destinationURL: url
                ) { progress in
                    if case .working = phase {
                        phase = .working(progress, isLink: false)
                    }
                }
                phase = .done(url, randomPassword: randomPw)
            } catch is CancellationError {
                phase = .form
                model.showToast("已取消导出")
            } catch {
                phase = .failed(Self.exportError(error))
            }
        }
    }

    private func startExportLink(from form: ExportSheetSpec) {
        guard activeTask == nil, canStartExport else { return }
        let includeSecret = hasExportableSecret
        let secretPassphrase = normalizedPassphrase
        let randomPw = isRandomPassword ? secretPassphrase : nil
        let store = model.store
        let client = linkClient
        // Any leftover is read again when the form returns; the new link's page must not inherit its state.
        revokeError = nil
        previousLinkNotice = nil
        pendingCleanup = nil
        phase = .working(.init(stage: .preparingVM, isLinkExport: true), isLink: true)
        let transferToken = model.beginBackupTransfer(.uploading)
        activeTask = Task { @MainActor in
            defer {
                model.endBackupTransfer(transferToken)
                activeTask = nil
            }
            guard !form.needsSessionWarning(externalSessions: rt.externalSessions) else {
                phase = .form
                return
            }
            do {
                let receipt = try await AccountBackupCoordinator.exportAccountToLink(
                    host: rt,
                    store: store,
                    passphrase: secretPassphrase,
                    includeProxySecret: includeSecret,
                    client: client
                ) { progress in
                    if case .working = phase {
                        phase = .working(progress, isLink: true)
                    }
                }
                phase = .linkCreated(receipt, randomPassword: randomPw)
            } catch is CancellationError {
                if store.loadBackupLinkRecord(for: rt.id, expectedMachineIDB64: rt.config.machineIdB64)?.activationPending != nil {
                    model.sheet = nil
                } else {
                    phase = .form
                    model.showToast("已取消导出")
                }
            } catch let err as BackupLinkError {
                phase = .failed(err.userMessage)
            } catch {
                phase = .failed(Self.exportError(error))
            }
        }
    }

    private func revokeCurrentLink(_ receipt: BackupLinkReceipt, randomPassword: String?) {
        guard !isRevoking else { return }
        isRevoking = true
        revokeError = nil
        let store = model.store
        let revocation = BackupLinkRevocation(accountID: rt.id, machineIDB64: rt.config.machineIdB64, linkID: receipt.linkID)
        let client = linkClient
        activeTask = Task { @MainActor in
            defer {
                isRevoking = false
                activeTask = nil
            }
            switch await revocation.run(revokeToken: receipt.revokeToken, client: client, store: store) {
            case .ended(let notice, let localCleared):
                pendingCleanup = localCleared ? nil : revocation
                phase = .linkCreated(receipt, randomPassword: randomPassword, revokeNotice: notice, isRevoked: true)
            case .failed(let message):
                revokeError = message
            }
        }
    }

    /// The server already answered; only the local record is retried.
    private func retryLocalCleanup(_ revocation: BackupLinkRevocation) {
        guard revocation.clearLocal(store: model.store) else { return }
        pendingCleanup = nil
        loadPreviousLink()
    }

    /// Local read only. An unreadable record keeps what is shown, so the user can try again.
    private func loadPreviousLink() {
        confirmsPreviousRevoke = false
        switch model.store.readBackupLinkRecord(for: rt.id, expectedMachineIDB64: rt.config.machineIdB64) {
        case .loaded(let record):
            let isLive = record.active.map { Date() < $0.expiresAt } ?? false
            previousLink = isLive && record.activationPending == nil ? record : nil
        case .missing:
            previousLink = nil
        case .unreadable:
            break
        }
    }

    private func revokePreviousLink() {
        guard activeTask == nil, !isRevoking, let snapshot = previousLink, let link = snapshot.active else { return }
        isRevoking = true
        revokeError = nil
        previousLinkNotice = nil
        let store = model.store
        let revocation = BackupLinkRevocation(accountID: rt.id, machineIDB64: snapshot.accountMachineIDB64, linkID: link.linkID)
        let client = linkClient
        activeTask = Task { @MainActor in
            defer {
                isRevoking = false
                activeTask = nil
            }
            switch await revocation.run(revokeToken: link.revokeToken, snapshot: snapshot, client: client, store: store) {
            case .ended(let notice, let localCleared):
                previousLinkNotice = notice
                pendingCleanup = localCleared ? nil : revocation
            case .failed(let message):
                revokeError = message
            }
            loadPreviousLink()
        }
    }

    static func formatExpiryDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M 月 d 日"
        return formatter.string(from: date)
    }

    static func exportError(_ error: Error) -> String {
        if let linkErr = error as? BackupLinkError {
            return linkErr.userMessage
        }
        return UserErrorFormatter.message(error)
    }

    private func cancelExport() {
        // P1-D: If complete was already issued, cancel closes the sheet without clearing activation_pending.
        if model.store.loadBackupLinkRecord(for: rt.id, expectedMachineIDB64: rt.config.machineIdB64)?.activationPending != nil {
            activeTask?.cancel()
            model.sheet = nil
            return
        }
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
            RestorePickFileForm(flow: flow, chooseBackupFile: chooseBackupFile, handleFileDrop: handleFileDrop)

        case .verifyingLink:
            Text("正在验证密码…")
                .font(.cc(.body, weight: .medium))
                .foregroundStyle(Palette.ink)
            WizardProgressBar(value: 0.08)

        case .downloading(let received, let total):
            Text(total > 0
                 ? "正在下载 \(BackupLinkError.formatMB(received)) / \(BackupLinkError.formatMB(total))"
                 : "正在下载…")
                .font(.cc(.body, weight: .medium))
                .foregroundStyle(Palette.ink)
            WizardProgressBar(value: total > 0 ? min(1, Double(received) / Double(total)) : 0.1)
            Text(RestoreSheetSpec.downloadingNote)
                .font(.cc(.footnote))
                .foregroundStyle(Palette.ink3)

        case .downloadInterrupted(let received, let total):
            Text("下载中断，已下载 \(BackupLinkError.formatMB(received)) / \(BackupLinkError.formatMB(total))。")
                .font(.cc(.body, weight: .medium))
                .foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            WizardProgressBar(value: total > 0 ? min(1, Double(received) / Double(total)) : 0)
            Text("连上网后点「继续下载」，不用从头开始。")
                .font(.cc(.footnote))
                .foregroundStyle(Palette.ink3)
                .fixedSize(horizontal: false, vertical: true)

        case .inspecting(let progress), .restoring(_, let progress):
            Text(progress.label)
                .font(.cc(.body, weight: .medium))
                .foregroundStyle(Palette.ink)
            WizardProgressBar(value: progress.fraction)

        case .preview(let inspected):
            previewContent(inspected)

        case .failed(let message, _), .createdIncomplete(_, let message):
            ErrorNote(text: message)

        case .ready(let id, _):
            let rt = model.runtime(id)
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").font(.cc(.status)).foregroundStyle(Palette.green)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(rt?.config.displayName ?? id.rawValue) 已恢复").bold().foregroundStyle(Palette.ink)
                    if let pendingNote = spec.pendingNote {
                        Text(pendingNote).font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                    }
                    if let note = spec.browserNote {
                        Text(note).font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                    }
                }
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func previewContent(_ inspected: AccountBackupCoordinator.InspectedBackup) -> some View {
        let m = inspected.manifest
        Text(inspected.backupDetails)
            .font(.cc(.caption))
            .foregroundStyle(Palette.ink2)

        CCFormField("环境名称") {
            CCTextField(text: $flow.displayName, placeholder: "环境名称", error: flow.nameError)
        }

        let contents = flow.contents(for: inspected)
        HStack(spacing: 6) {
            badge(contents.claudeLabel)
            badge(contents.browserLabel)
        }
        if inspected.restoresFixedNode, !inspected.hasProxySecret {
            badge("需重绑网络")
        }

        if inspected.hasProxySecret {
            Text(flow.probeState.nodeLine(endpoint: inspected.endpointPreview))
                .font(.cc(.footnote, weight: .medium))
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
            Toggle("使用本机网络（共用 Mac 出口 IP，默认离线）", isOn: $flow.allowHostDirect)
                .toggleStyle(.checkbox)
                .controlSize(.small)
        }

        if let srcMajor = m.source.chromiumMajor,
           let dstMajor = model.localChromiumMajor,
           m.contents.hasBrowserState,
           dstMajor < srcMajor {
            let downgradeText = m.contents.hasClaudeState
                ? "当前浏览器版本（Chromium \(dstMajor)）低于备份来源（\(srcMajor)），需跳过浏览器资料才能恢复。"
                : "当前浏览器版本（Chromium \(dstMajor)）低于备份来源（\(srcMajor)），请在浏览器版本不低于来源的 cchouse 上恢复。"
            NoteBox(tone: flow.claudeOnlyOverride ? .amber : .red, text: downgradeText)
            if m.contents.hasClaudeState {
                Toggle("跳过浏览器资料", isOn: $flow.claudeOnlyOverride)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
            }
        }

        if !m.account.sharedFolderNames.isEmpty {
            Text("原项目文件夹：\(m.account.sharedFolderNames.joined(separator: "、"))")
                .font(.cc(.caption))
                .foregroundStyle(Palette.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func badge(_ title: String) -> some View {
        Text(title)
            .font(.cc(.caption, weight: .medium))
            .foregroundStyle(Palette.ink2)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(Palette.pillSurface))
    }

    var footer: CCSheetFooter {
        let cancel = CCSheetFooter.Action(title: "取消", cancels: true) { model.sheet = nil }
        switch flow.phase {
        case .pickFile:
            return CCSheetFooter(secondary: cancel,
                                 primary: .init(title: spec.primaryTitle ?? "继续", disabled: !flow.canInspect) {
                flow.inspectSelected()
            })
        case .verifyingLink, .downloading, .inspecting, .restoring:
            return CCSheetFooter(secondary: .init(title: "取消", cancels: true) { flow.cancelActive() })
        case .downloadInterrupted:
            return CCSheetFooter(secondary: cancel,
                                 primary: .init(title: spec.primaryTitle ?? "继续下载") {
                flow.inspectSelected()
            })
        case .preview(let inspected):
            return CCSheetFooter(leading: .init(title: spec.secondaryTitle ?? "返回") { flow.reselectFile(inspected) },
                                 secondary: cancel,
                                 primary: .init(title: spec.primaryTitle ?? "恢复", disabled: !flow.canRestore(inspected)) {
                flow.startRestore(inspected)
            })
        case .failed(_, let inspected):
            return CCSheetFooter(leading: .init(title: spec.secondaryTitle ?? "返回") { flow.returnFromFailure(inspected) },
                                 secondary: cancel)
        case .createdIncomplete(let id, _):
            return CCSheetFooter(primary: .init(title: spec.primaryTitle ?? "前往环境") { finish(id) })
        case .ready(let id, _):
            return CCSheetFooter(leading: spec.secondaryTitle.map { title in
                .init(title: title) { finish(id) }
            }, primary: .init(title: spec.primaryTitle ?? "完成") {
                if let rt = model.runtime(id), NodeWizard.needsBinding(rt) {
                    model.selectedID = id
                    model.tab = .overview
                    model.sheet = .replaceNode(rt)
                } else {
                    finish(id)
                    model.setTab(.browser)
                }
            })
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
        panel.prompt = "选择"
        PanelPresenter.present(panel, over: AppDelegate.shared?.window) { response in
            guard response == .OK, let url = panel.url else { return }
            flow.selectedURL = url
        }
    }

    struct DropValidationError: Error, Equatable {
        let message: String
    }

    static func validateDroppedBackupURL(_ url: URL) -> Result<URL, DropValidationError> {
        guard url.isFileURL else { return .failure(.init(message: "请拖入 .cchbackup 备份文件")) }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return .failure(.init(message: "请拖入 .cchbackup 备份文件，不支持文件夹"))
        }
        guard url.pathExtension.lowercased() == "cchbackup" else {
            return .failure(.init(message: "仅支持 .cchbackup 格式的备份文件"))
        }
        return .success(url)
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else if let direct = item as? URL {
                url = direct
            } else {
                url = nil
            }
            guard let url else { return }
            Task { @MainActor in
                switch Self.validateDroppedBackupURL(url) {
                case .success(let validURL):
                    flow.selectedURL = validURL
                case .failure(let error):
                    flow.sourceError = error.message
                }
            }
        }
        return true
    }
}

private struct RestorePickFileForm: View {
    @ObservedObject var flow: RestoreFlow
    let chooseBackupFile: () -> Void
    let handleFileDrop: ([NSItemProvider]) -> Bool
    @State private var isDropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            CCFormField("备份") {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .center, spacing: 8) {
                        CCTextField(
                            text: Binding(
                                get: { flow.sourceInput },
                                set: { flow.setSourceInput($0) }
                            ),
                            placeholder: "粘贴备份链接，或拖入 / 选择备份文件",
                            invalid: flow.sourceError != nil
                        )
                        .help(flow.selectedURL?.path ?? "")
                        Button("选择文件…") { chooseBackupFile() }.buttonStyle(.cc)
                    }
                    if let sourceError = flow.sourceError {
                        Text(sourceError)
                            .font(.cc(.footnote))
                            .foregroundStyle(Palette.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            CCFormField("备份密码") {
                CCTextField(
                    text: Binding(
                        get: { flow.passphrase },
                        set: { newValue in
                            flow.passphrase = newValue
                            flow.passphraseError = nil
                        }
                    ),
                    placeholder: "输入备份时设置的密码",
                    style: .secure(reveal: $flow.showPassphrase),
                    error: flow.passphraseError
                )
            }
        }
        .padding(isDropTargeted ? 8 : 0)
        .background(
            RoundedRectangle(cornerRadius: Radius.field, style: .continuous)
                .fill(isDropTargeted ? Palette.accentSoft : .clear)
        )
        .hairlineBorder(RoundedRectangle(cornerRadius: Radius.field, style: .continuous),
                        isDropTargeted ? Palette.accent : .clear,
                        width: isDropTargeted ? 1.5 : 0)
        .animation(.easeOut(duration: 0.14), value: isDropTargeted)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers)
        }
    }
}

@MainActor
final class RestoreFlow: ObservableObject {
    typealias InspectedBackup = AccountBackupCoordinator.InspectedBackup
    typealias ProbeNode = (InspectedBackup, AccountStore) async throws -> AccountConfig.Probe?

    enum Phase {
        case pickFile
        case verifyingLink
        case downloading(receivedBytes: UInt64, totalBytes: UInt64)
        case downloadInterrupted(receivedBytes: UInt64, totalBytes: UInt64)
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
            let node = endpoint ?? "备份中的网络"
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
    @Published var sourceInput = ""
    @Published var selectedURL: URL? {
        didSet {
            if let url = selectedURL {
                if let prevLink = activeLinkID {
                    replacedLinkIDs.insert(prevLink)
                    activeLinkID = nil
                }
                sourceInput = url.lastPathComponent
                sourceError = nil
            }
        }
    }
    @Published var sourceError: String?
    @Published var passphrase = ""
    @Published var passphraseError: String?
    @Published var showPassphrase = false
    @Published var displayName = ""
    @Published var allowHostDirect = false
    @Published var claudeOnlyOverride = false
    @Published private(set) var phase: Phase
    @Published private(set) var probeState: ProbeState

    private let probeNode: ProbeNode
    private let linkClient: BackupLinkClient
    private var activeTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var isDismissed = false
    /// P0-1: Track only the current link source and links explicitly replaced in this restore session.
    private var activeLinkID: String?
    private var replacedLinkIDs: Set<String> = []

    init(model: AppModel, phase: Phase = .pickFile, probeState: ProbeState = .idle,
         probeNode: @escaping ProbeNode = AccountBackupCoordinator.probeRestoreNode,
         linkClient: BackupLinkClient = BackupLinkClient()) {
        self.model = model
        self.phase = phase
        self.probeState = probeState
        self.probeNode = probeNode
        self.linkClient = linkClient
    }

    func setSourceInput(_ value: String) {
        sourceInput = value
        sourceError = nil
        if let url = selectedURL, value == url.lastPathComponent {
            return
        }
        // User manually typed or pasted a link or path: keep the text verbatim and clear picked file URL.
        if selectedURL != nil {
            selectedURL = nil
        }
    }

    var skipBackupNode: Bool { probeState.failed }

    var spec: RestoreSheetSpec {
        let pending: Bool
        if case .ready(let id, _) = phase, let rt = model.runtime(id) { pending = NodeWizard.needsBinding(rt) }
        else { pending = false }
        return .derive(phase: phase, pendingNode: pending)
    }

    var canInspect: Bool {
        let hasSource = selectedURL != nil || !sourceInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasSource && !passphrase.isEmpty && model.canCreateAccount
    }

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

    func contents(for inspected: InspectedBackup) -> RestoreContentsSpec {
        RestoreContentsSpec(inspected, skipBrowser: claudeOnlyOverride)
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
        guard activeTask == nil, canInspect else { return }
        sourceError = nil
        passphraseError = nil
        let trimmedSource = sourceInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let inputPassphrase = passphrase
        let store = model.store

        if BackupLinkURL.isLinkCandidate(trimmedSource) {
            let allowLoopback: String? = {
                #if DEBUG
                return linkClient.allowsLoopbackHTTPForTesting ? "127.0.0.1" : nil
                #else
                return nil
                #endif
            }()
            guard let parsed = BackupLinkURL.parse(trimmedSource, allowLoopbackHost: allowLoopback) else {
                // Invalid link format -> inline error without any network request.
                sourceError = BackupLinkError.invalidLink.userMessage
                phase = .pickFile
                return
            }
            if let prevLink = activeLinkID, prevLink != parsed.linkID {
                replacedLinkIDs.insert(prevLink)
            }
            activeLinkID = parsed.linkID
            phase = .verifyingLink
            let client = linkClient
            let transferToken = model.beginBackupTransfer(.downloading)
            activeTask = Task {
                defer {
                    model.endBackupTransfer(transferToken)
                    activeTask = nil
                }
                do {
                    let localArchive = try await client.downloadAndVerify(
                        linkID: parsed.linkID,
                        passphrase: inputPassphrase,
                        paths: store.paths
                    ) { dlPhase in
                        Task { @MainActor [self] in
                            guard !self.isDismissed else { return }
                            switch dlPhase {
                            case .verifyingPassword:
                                self.phase = .verifyingLink
                            case .downloading(let received, let total):
                                self.phase = .downloading(receivedBytes: received, totalBytes: total)
                            }
                        }
                    }
                    guard !Task.isCancelled else {
                        if !isDismissed { phase = .pickFile }
                        return
                    }
                    phase = .inspecting(.init(stage: .decrypting(completedBytes: 0, totalBytes: 0)))
                    let inspected = try await AccountBackupCoordinator.inspectBackup(
                        archiveURL: localArchive, passphrase: inputPassphrase, store: store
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
                } catch let err as BackupLinkError {
                    guard !isDismissed else { return }
                    if Task.isCancelled {
                        phase = .pickFile
                        return
                    }
                    switch err {
                    case .wrongPassword:
                        passphraseError = err.userMessage
                        phase = .pickFile
                    case .downloadInterrupted(let received, let total):
                        phase = .downloadInterrupted(receivedBytes: received, totalBytes: total)
                    default:
                        sourceError = err.userMessage
                        phase = .pickFile
                    }
                } catch BackupContainer.Error.corruptOrWrongPassphrase {
                    if !isDismissed {
                        passphraseError = BackupLinkError.wrongPassword.userMessage
                        phase = .pickFile
                    }
                } catch {
                    if !isDismissed {
                        if Task.isCancelled { phase = .pickFile }
                        else { phase = .failed(UserErrorFormatter.message(error), nil) }
                    }
                }
            }
            return
        }

        if let prevLink = activeLinkID {
            replacedLinkIDs.insert(prevLink)
            activeLinkID = nil
        }
        let fileURL = selectedURL ?? URL(fileURLWithPath: trimmedSource)
        phase = .inspecting(.init(stage: .decrypting(completedBytes: 0, totalBytes: 0)))
        activeTask = Task {
            defer { activeTask = nil }
            do {
                let inspected = try await AccountBackupCoordinator.inspectBackup(
                    archiveURL: fileURL, passphrase: inputPassphrase, store: store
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
            } catch BackupContainer.Error.corruptOrWrongPassphrase {
                if !isDismissed {
                    passphraseError = BackupLinkError.wrongPassword.userMessage
                    phase = .pickFile
                }
            } catch {
                if !isDismissed { phase = .failed(UserErrorFormatter.message(error), nil) }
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
                else { outcome = .failed("无法检测网络") }
            } catch let failure as NodeProbeRunner.Failure {
                let reason = failure.label == "失败" ? "\(failure.step.title)未通过" : failure.label
                outcome = .failed("检测失败：\(reason)")
            } catch {
                // Use fixed labels for errors outside the runner. A parser error can contain backup data.
                outcome = .failed("网络配置无法检测")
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
            restoreBrowserState: contents(for: inspected).restoreBrowserState
        )
        let skipNode = skipBackupNode
        let probe = probeState.probe
        let store = model.store
        let targetMajor = model.localChromiumMajor
        let linkIDsToClean = Set([activeLinkID].compactMap { $0 }).union(replacedLinkIDs)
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
                    targetBaseChromiumMajor: targetMajor, linkIDsToCleanOnSuccess: linkIDsToClean,
                    makeRuntime: { [model] config in model.added(config) },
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

    static func formatBackupDetails(createdAt: Date, sourceAppVersion: String, now: Date = Date()) -> String {
        let rel = Fmt.relative(createdAt, now: now)
        let when = rel == "刚刚" ? "刚刚备份" : "备份于 \(rel)"
        return "\(when) · cchouse \(sourceAppVersion)"
    }

    var backupDetails: String {
        Self.formatBackupDetails(createdAt: createdAt, sourceAppVersion: sourceAppVersion)
    }
}

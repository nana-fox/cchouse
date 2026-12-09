import AppKit
import CCHCore
import Combine
import Foundation

/// App-wide state behind the single window, the menu bar extra and the control socket.
@MainActor
final class AppModel: ObservableObject {
    static weak var shared: AppModel?

    enum Tab: String, CaseIterable, Identifiable {
        case overview, browser, terminal
        var id: String { rawValue }
        var title: String { self == .overview ? "概览" : (self == .browser ? "浏览器" : "终端") }
        /// ⌘1 / ⌘2 / ⌘3 (视图 menu).
        var keyEquivalent: String { String((Self.allCases.firstIndex(of: self) ?? 0) + 1) }
        var shortcutLabel: String { "⌘" + keyEquivalent }
    }

    struct Toast: Identifiable, Equatable {
        let id = UUID()
        var message: String
        var undo: (() -> Void)?
        var localizationKey: String? = nil
        var arguments: [String] = []
        static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
    }

    enum Dialog: Identifiable {
        case shutdown(AccountRuntime)
        case reset(AccountRuntime)
        case delete(AccountRuntime)
        case folderWarning(AccountRuntime, snapshot: FolderSnapshot, warning: FolderPolicy.Warning, alias: String?)
        case error(String)
        case recoveryError(String)

        var id: String {
            switch self {
            case .shutdown(let r): return "shutdown-\(r.id)"
            case .reset(let r): return "reset-\(r.id)"
            case .delete(let r): return "delete-\(r.id)"
            case .folderWarning(let r, let p, _, _): return "warn-\(r.id)-\(p.realPath)"
            case .error(let m): return "error-\(m)"
            case .recoveryError: return "recovery-error"
            }
        }
    }

    enum Sheet: Identifiable {
        case accountEntry(AccountEntryMode, prefill: String?)
        /// 更换 / 配置 / 升级 node (the wizard picks its flavor from the account's network mode).
        case replaceNode(AccountRuntime)
        case exportBackup(AccountRuntime)
        case preferences
        case firstAccount
        /// 获取 / 更新系统底包 (download or import).
        case baseSetup
        case guide
        var id: String {
            switch self {
            case .accountEntry: return "account-entry"
            case .replaceNode(let r): return "replace-\(r.id)"
            case .exportBackup(let r): return "export-\(r.id)"
            case .firstAccount: return "first-account"
            case .preferences: return "prefs"
            case .baseSetup: return "base"
            case .guide: return "guide"
            }
        }
    }

    @Published private(set) var runtimes: [AccountRuntime] = [] {
        didSet { hostRevocations.replace(runtimes.map(\.hostRevocation)) }
    }
    private let hostRevocations = HostRevocationRegistry()
    @Published var selectedID: AccountID? { didSet { if oldValue != selectedID { selectionChanged() } } }
    @Published var tab: Tab = .overview
    @Published var oauthPending: AccountID?
    /// Accounts whose host→guest clipboard is suspended after a programmatic focus (UI hint).
    @Published private(set) var clipboardPaused: Set<AccountID> = []
    @Published var imeVisible = false
    /// Preserved across the first-run preparation page and the 0-account welcome page.
    @Published var onboardingSlide: OnboardingSpec.Slide = .isolation
    /// Bumped when 从备份恢复账号… is asked for while the account-entry sheet is already open.
    @Published private(set) var accountEntryRestoreRequest = 0
    @Published var toast: Toast?
    @Published var dialog: Dialog?
    @Published var sheet: Sheet? {
        didSet {
            if case .firstAccount? = oldValue, sheet?.id != oldValue?.id {
                // Clear proxy fields while preserving the unfinished non-secret settings.
                if runtimes.isEmpty, global.firstEnvironment != nil {
                    global.firstEnvironment?.confirmed = false
                    store.saveState(global)
                    firstUseStage = .configure
                }
                firstWizard = makeFirstWizard()
            }
            if case .accountEntry? = oldValue, sheet?.id == nil,
               runtimes.isEmpty, global.firstEnvironment?.restore == true {
                global.firstEnvironment?.confirmed = false
                store.saveState(global)
                firstUseStage = .review
            }
            // Changing the node may restart the VM: not while another operation owns it.
            if case .replaceNode(let rt)? = sheet, !lifecycleAllowed(rt) { sheet = nil }
        }
    }
    let interfaceBundle: Bundle
    @Published var global: GlobalState
    @Published private(set) var baseInfo: BaseManifest?
    var baseAvailable: Bool { baseInfo != nil }
    var baseVersion: String? { baseInfo?.version }
    var baseUpdateAvailable: Bool {
        RuntimeFreshness.updateAvailable(installedDiskID: baseInfo?.diskID, bundledDiskID: baseSetup.manifest?.diskID)
    }
    private(set) var baseSetup: BaseSetup!
    /// 检查更新 / 诊断包 / 磁盘占用.
    let maintenance: MaintenanceCenter
    enum FirstUseStage { case welcome, preview, configure, review, progress }
    @Published var firstUseStage: FirstUseStage = .welcome
    lazy var firstWizard: NodeWizard = makeFirstWizard()

    private func makeFirstWizard() -> NodeWizard {
        let wizard = NodeWizard(model: self, kind: .new, prefill: nil)
        if let draft = global.firstEnvironment {
            wizard.name = draft.name
            wizard.netMode = draft.network
        }
        return wizard
    }
    /// Claude Code downloaded once on the Mac (host network) and shared by every account.
    let claudeCache: ClaudeCache
    private lazy var netWatcher = HostNetworkWatcher(pathChanged: { [hostRevocations] change in
        hostRevocations.hostPathChanged(change)
    }, pathActions: .init(
        invalidate: { [weak self] path in self?.runtimes.forEach { $0.hostNetworkInvalidated(path) } },
        restored: { [weak self] path in self?.runtimes.forEach { $0.hostNetworkRestored(path) } },
        recoverAtEpoch: { [weak self] _, epoch in self?.runtimes.forEach { $0.hostNetworkRecovered(hostEpoch: epoch) } }
    ))
    private var recoveryAccountIDs: Set<AccountID> = []
    /// 偏好设置 → cch 命令行工具.
    @Published private(set) var cliStatus: CLIInstaller.Status = CLIInstaller.current.status

    let store: AccountStore
    /// Exclusive per-data-root lock, held for the life of the process (released by the kernel on exit).
    private let instanceLock: InstanceLock
    private var control: ControlServer?
    @Published private(set) var isQuitting = false
    private var quitWaiters: [() -> Void] = []
    private var quitFinished = false
    private var bag: [AccountID: AnyCancellable] = [:]
    private var toastTimer: Timer?
    private var clipboardTimer: Timer?
    private var clipboard = ClipboardBridge()
    /// Completions waiting on a `clipboard_set` guestd has not answered yet, per account and pasteboard changeCount.
    private var hostPushWaiters: [AccountID: [Int: [() -> Void]]] = [:]
    private var oauthTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    /// Fires whenever any runtime changes (menu bar extra, sidebar dots).
    let anyChange = PassthroughSubject<Void, Never>()

    /// Throws `DataLayout.Refusal` when the data root is not ours (AppDelegate alerts and quits);
    /// a refusal that turns up later, on any write, is shown every time via `layoutRefused`.
    convenience init(paths: CCHPaths = .resolve()) throws {
        try self.init(paths: paths, secrets: nil)
    }

    init(paths: CCHPaths, secrets: SecretStore?, runtimeBundle: Bundle = .main, interfaceBundle: Bundle = .main,
         makeClaudeCache: ((CCHPaths) -> ClaudeCache)? = nil) throws {
        self.interfaceBundle = interfaceBundle
        store = AccountStore(paths: paths, secrets: secrets)
        try store.prepareDirectories()
        // Only the instance holding run/app.lock may reap: a second copy must never kill a live
        // instance's Xray children (it throws InstanceLock.Busy and AppDelegate quits).
        instanceLock = try InstanceLock.acquire(paths.runDir.appendingPathComponent("app.lock"))
        try store.ensureLayout()
        #if DEBUG
        let previewRoot = Self.isSafeUIPreviewRoot(paths.root, environment: ProcessInfo.processInfo.environment)
        let recovery = previewRoot ? AccountStore.Recovery() : Self.performStartupRecovery(paths: paths, store: store)
        #else
        let recovery = Self.performStartupRecovery(paths: paths, store: store)
        #endif
        global = store.loadState()
        maintenance = MaintenanceCenter(paths: paths)
        claudeCache = makeClaudeCache?(paths) ?? ClaudeCache(paths: paths)
        baseInfo = store.baseInfo
        var loaded = store.loadAllReporting()
        var clipboardMigrationError: Error?
        #if DEBUG
        if !previewRoot {
            do { global = try store.migrateClipboardOptOut(global, accounts: &loaded) }
            catch { clipboardMigrationError = error }
        }
        #else
        do { global = try store.migrateClipboardOptOut(global, accounts: &loaded) }
        catch { clipboardMigrationError = error }
        #endif
        let legacyClipboardDisabled = !global.clipboardSync
        runtimes = loaded.configs.map { AccountRuntime(config: $0, store: store, legacyClipboardDisabled: legacyClipboardDisabled) }
        clearFirstUseDraftAfterAccountAdded()
        runtimes.forEach(wire)
        selectedID = global.selectedAccount.flatMap { id in runtimes.first { $0.id == id }?.id } ?? runtimes.first?.id
        AppModel.shared = self
        baseSetup = BaseSetup(store: store, claudeCache: claudeCache, bundle: runtimeBundle) { [weak self] ok in self?.setupFinished(ok) }
        // 「+ 新建账号」 and the menu follow the download / install state (canCreateAccount).
        let interruptedSetup = baseSetup.downloadPaused || baseSetup.hasPartial
        if runtimes.isEmpty, global.firstEnvironment?.confirmed == true || (global.firstEnvironment == nil && interruptedSetup) {
            firstUseStage = showsSetupPage ? .progress : .review
        } else if runtimes.isEmpty, global.firstEnvironment?.restore == true {
            firstUseStage = .review
        } else if firstUseScreen.startsAtConfiguration {
            firstUseStage = .configure
        }
        baseSetupSink = baseSetup.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        normalizeDefault()
        store.onLayoutRefusal = { [weak self] r in
            if Thread.isMainThread { MainActor.assumeIsolated { self?.layoutRefused(r) } }
            else { DispatchQueue.main.async { self?.layoutRefused(r) } }
        }
        var recovered: [String] = []
        if !recovery.bindingRecovered.isEmpty {
            recovered.append("已处理上次中断的代理绑定："
                             + recovery.bindingRecovered.map(\.rawValue).joined(separator: "、"))
        }
        if !recovery.bindingFailed.isEmpty {
            recovered.append("以下账号的代理绑定恢复失败，暂不加载：\n"
                             + recovery.bindingFailed.map { "\($0.0)：\($0.1)" }.joined(separator: "、"))
        }
        if !recovery.resetRecovered.isEmpty {
            recovered.append("上次中断的重置已恢复："
                             + recovery.resetRecovered.map(\.rawValue).joined(separator: "、"))
        }
        if !recovery.resetFailed.isEmpty {
            recovered.append("以下账号的重置恢复失败，暂不加载：\n"
                             + recovery.resetFailed.map { "\($0.0)：\($0.1)" }.joined(separator: "、"))
        }
        if !recovery.failed.isEmpty {
            recovered.append("以下账号的事务恢复需要处理，暂不加载：\n"
                             + recovery.failed.map { "\($0.0)：\($0.1)" }.joined(separator: "\n"))
        }
        // Only what still needs the user (an account that could not be loaded) is a dialog; an
        // automatic recovery that worked is a toast once the window is up.
        var blocking = recovered.filter { $0.hasPrefix("以下账号") }
        let informational = recovered.filter { !$0.hasPrefix("以下账号") }
        if !loaded.failures.isEmpty {
            blocking.append("以下账号未加载：\n" + loaded.failures.map { "\($0.0)：\($0.1)" }.joined(separator: "\n"))
        }
        if !recovery.cleanupFailures.isEmpty {
            blocking.append("账号清理未完成，重启 cchouse 将重试：\n" + recovery.cleanupFailures.map { "\($0)" }.joined(separator: "\n"))
        }
        if let error = loaded.enumerationError { blocking.append("账号列表无法读取：\(error)") }
        if clipboardMigrationError != nil { blocking.append("剪贴板设置暂未迁移，同步仍关闭。请重启 cchouse 重试。") }
        recoveryAccountIDs = Set((recovery.failed + recovery.bindingFailed + recovery.resetFailed + loaded.failures).map(\.0))
        if !blocking.isEmpty {
            let message = blocking.joined(separator: "\n\n")
            dialog = !recovery.failed.isEmpty || !recovery.bindingFailed.isEmpty || !recovery.resetFailed.isEmpty || !loaded.failures.isEmpty || !recovery.cleanupFailures.isEmpty
                ? .recoveryError(message) : .error(message)
        }
        if !informational.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self else { return }
                let duration: TimeInterval = 6
                self.showToast(informational.joined(separator: "；"), duration: duration)
            }
        }
        NSLog("cchouse: data \(paths.root.path); node secrets: \(store.secrets.kind.label)")
        #if DEBUG
        if !previewRoot { startRuntimeServices(paths: paths) }
        #else
        startRuntimeServices(paths: paths)
        #endif
        maintenanceSink = maintenance.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        claudeSink = claudeCache.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        claudeCache.refresh()
        #if DEBUG
        applyUIPreviewStateIfRequested()
        #endif
    }

    private static func performStartupRecovery(paths: CCHPaths, store: AccountStore) -> AccountStore.Recovery {
        // Before any account starts: kill Xray children orphaned by a crashed previous instance.
        XraySupervisor.reapOrphans(runDir: paths.runDir)
        BaseSetup.cleanStaging(in: paths)
        store.cleanBackupStaging()
        return store.recoverInterruptedTransactions()
    }

    private func startRuntimeServices(paths: CCHPaths) {
        let server = ControlServer(path: paths.controlSocket, model: self)
        do { try server.start(); control = server } catch { NSLog("cchouse: control.sock: \(error)") }
        clipboardTimer = mainTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.clipboardTick() }
        // A VM that slept with the Mac resumes with a stale clock: re-sync every running guest on wake.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                         object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.runtimes.forEach { $0.syncGuestClock() } }
        }
        netWatcher.start()
    }

    #if DEBUG
    static let uiPreviewMarkerName = ".cch-ui-preview-fixture"
    static let uiPreviewMarkerContent = "cch-ui-preview-fixture"

    private(set) var isUIPreviewMode = false

    static func isSafeUIPreviewRoot(_ root: URL, environment: [String: String], devBuild: Bool = AppDelegate.isDevBuild()) -> Bool {
        guard environment["CCH_UI_PREVIEW"] == "1", devBuild else { return false }
        let fm = FileManager.default
        let resolvedURL = root.resolvingSymlinksInPath()
        let resolved = resolvedURL.path
        let tempRoot = fm.temporaryDirectory.resolvingSymlinksInPath().path
        let normalizedTemp = tempRoot.hasSuffix("/") ? tempRoot : tempRoot + "/"
        let privateTemp = normalizedTemp.hasPrefix("/private/") ? normalizedTemp : "/private" + normalizedTemp
        let inTemp = resolved.hasPrefix("/private/tmp/")
            || resolved.hasPrefix("/tmp/")
            || resolved.hasPrefix(normalizedTemp)
            || resolved.hasPrefix(privateTemp)
        guard inTemp else { return false }
        let marker = resolvedURL.appendingPathComponent(uiPreviewMarkerName)
        guard let attrs = try? fm.attributesOfItem(atPath: marker.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let content = try? String(contentsOf: marker, encoding: .utf8),
              content.trimmingCharacters(in: .whitespacesAndNewlines) == uiPreviewMarkerContent else {
            return false
        }
        if fm.fileExists(atPath: resolvedURL.appendingPathComponent("secrets").path) { return false }
        let accountsDir = resolvedURL.appendingPathComponent("accounts")
        if let children = try? fm.contentsOfDirectory(at: accountsDir, includingPropertiesForKeys: nil) {
            for child in children {
                if fm.fileExists(atPath: child.appendingPathComponent("disk.raw").path) { return false }
            }
        }
        return true
    }

    private func applyUIPreviewStateIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard Self.isSafeUIPreviewRoot(store.paths.root, environment: env) else { return }
        isUIPreviewMode = true
        if env["CCH_PREVIEW_SHOWCASE"] == "1" {
            if let work = runtimes.first(where: { $0.id.rawValue == "work" }) {
                let status = ClaudeStatus(
                    loggedIn: true,
                    email: "alice@example.com",
                    plan: "Max",
                    rate5hPct: 28,
                    rate5hReset: String(Int(Date().addingTimeInterval(3 * 3600 + 40 * 60).timeIntervalSince1970)),
                    rate7dPct: 44,
                    rate7dReset: String(Int(Date().addingTimeInterval(4 * 86400).timeIntervalSince1970)),
                    source: "preview",
                    fetchedAt: Date()
                )
                work.applyUIPreviewState(mode: .fixedNode, claude: status, externalSessions: 1, showcase: true)
                if let folder = work.config.sharedFolders.first {
                    work.terminal.cwd = projectGuestPath(folder, in: work)
                }
            }
            if let sandbox = runtimes.first(where: { $0.id.rawValue == "sandbox" }) {
                sandbox.applyUIPreviewState(mode: .hostDirect, claude: nil)
            }
        } else {
            if let cc01 = runtimes.first(where: { $0.id.rawValue == "cc01" }) {
                let status = ClaudeStatus(
                    loggedIn: true,
                    email: "alice@example.com",
                    plan: "Max",
                    rate5hPct: 28,
                    rate5hReset: String(Int(Date().addingTimeInterval(3 * 3600 + 40 * 60).timeIntervalSince1970)),
                    rate7dPct: 44,
                    rate7dReset: String(Int(Date().addingTimeInterval(4 * 86400).timeIntervalSince1970)),
                    source: "preview",
                    fetchedAt: Date()
                )
                cc01.applyUIPreviewState(mode: .fixedNode, claude: status)
            }
            if let local = runtimes.first(where: { $0.id.rawValue == "local" }) {
                local.applyUIPreviewState(mode: .hostDirect, claude: nil)
            }
        }
        if let acct = env["CCH_PREVIEW_ACCOUNT"].flatMap(AccountID.init), let rt = runtime(acct) {
            selectedID = rt.id
        }
        if let tabRaw = env["CCH_PREVIEW_TAB"], let targetTab = Tab(rawValue: tabRaw) {
            tab = targetTab
        }
        if let sheetKind = env["CCH_PREVIEW_SHEET"] {
            switch sheetKind {
            case "newAccount":
                sheet = .accountEntry(.new, prefill: nil)
            case "preferences":
                sheet = .preferences
            case "guide":
                sheet = .guide
            default:
                break
            }
        }
    }
    #endif
    private var maintenanceSink: AnyCancellable?
    private var claudeSink: AnyCancellable?
    private var baseSetupSink: AnyCancellable?

    /// Every refused write surfaces as an explicit error; nothing is written (AccountStore.ensureLayout).
    private(set) var layoutRefusals = 0
    func layoutRefused(_ r: DataLayout.Refusal) {
        layoutRefusals += 1
        dialog = .error("cchouse 无法使用这个数据目录，本次操作未保存：\(r)")
    }

    /// Removes run/control.sock on quit so the CLI sees "not running" immediately.
    func shutdownControl() { control?.stop(); control = nil }

    var selected: AccountRuntime? { runtimes.first { $0.id == selectedID } }
    func runtime(_ id: AccountID) -> AccountRuntime? { runtimes.first { $0.id == id } }

    private func wire(_ rt: AccountRuntime) {
        rt.preparationBlocksStart = { [weak self] in self?.baseSetup?.isWorking == true }
        rt.onGuestEvent = { [weak self] rt, e in self?.guestEvent(rt, e) }
        bag[rt.id] = rt.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.anyChange.send() }
        }
    }

    private func selectionChanged() {
        imeVisible = false
        if tab != .overview, selected?.lifecycleRefusal != nil { tab = .overview }
        global.selectedAccount = selectedID
        #if DEBUG
        if !isUIPreviewMode { store.saveState(global) }
        #else
        store.saveState(global)
        #endif
        anyChange.send()
    }

    var baseNeedsSetup: Bool { !baseAvailable }

    var localChromiumMajor: Int? {
        baseSetup.manifest?.debPackages
            .first(where: { $0.name == "chromium" })
            .flatMap { LogicalStateScripts.parseChromiumMajor($0.version) }
    }

    var showsSetupPage: Bool { baseNeedsSetup || !claudeCache.isInstalled }

    var canCreateAccount: Bool {
        !isQuitting && Self.canCreateAccount(baseNeedsSetup: showsSetupPage, baseWorking: baseSetup.isWorking,
                                            claudeWorking: claudeCache.isWorking)
    }

    nonisolated static func canCreateAccount(baseNeedsSetup: Bool, baseWorking: Bool = false, claudeWorking: Bool = false) -> Bool {
        !baseNeedsSetup && !baseWorking && !claudeWorking
    }

    /// 新建账号's tooltip (sidebar and welcome page): the shortcut, or why it is off right now.
    var newAccountHelp: String {
        Self.newAccountHelp(quitting: isQuitting, baseNeedsSetup: baseNeedsSetup, claudeMissing: !claudeCache.isInstalled,
                            baseWorking: baseSetup.isWorking, claudeWorking: claudeCache.isWorking)
    }

    nonisolated static func newAccountHelp(quitting: Bool, baseNeedsSetup: Bool, claudeMissing: Bool,
                                           baseWorking: Bool, claudeWorking: Bool) -> String {
        if quitting { return "cchouse 正在退出" }
        if baseWorking { return "正在准备运行环境，完成后可新建" }
        if claudeWorking { return "正在下载 Claude Code，完成后可新建" }
        if baseNeedsSetup { return "运行环境未就绪，完成准备后可新建" }
        if claudeMissing { return "Claude Code 未下载，完成准备后可新建" }
        return "新建账号（⌘N）"
    }

    func newAccount(prefill: String? = nil) {
        showAccountEntry(.new, prefill: prefill)
    }

    func restoreBackup() {
        showAccountEntry(.restore)
    }

    private func showAccountEntry(_ mode: AccountEntryMode, prefill: String? = nil) {
        guard canCreateAccount else { return }
        // The presented sheet owns the mode and both drafts until it closes; ⇧⌘R on its 新建 page
        // asks it to switch to 恢复 in place (it ignores the request on any later page).
        if case .accountEntry? = sheet {
            if mode == .restore { accountEntryRestoreRequest += 1 }
            return
        }
        sheet = .accountEntry(mode, prefill: prefill)
    }

    var firstUseScreen: FirstUseScreenSpec {
        .derive(hasAccounts: !runtimes.isEmpty || !recoveryAccountIDs.isEmpty,
                hasDraft: global.firstEnvironment != nil)
    }

    var showsFirstUse: Bool { firstUseScreen.showsGuide }

    func rememberFirstUse(restore: Bool, confirmed: Bool = false) {
        global.firstEnvironment = FirstEnvironmentDraft(name: firstWizard.name, network: firstWizard.netMode,
                                                      restore: restore, confirmed: confirmed)
        store.saveState(global)
    }

    func confirmFirstUse() {
        guard firstUseStage == .review, !baseSetup.isWorking, !isQuitting else { return }
        rememberFirstUse(restore: global.firstEnvironment?.restore == true, confirmed: true)
        firstUseStage = .progress
        if canCreateAccount { continueFirstUseAfterPreparation() } else { startRuntimePreparation() }
    }

    func returnToFirstUseReview() {
        guard showsFirstUse, !baseSetup.isWorking else { return }
        rememberFirstUse(restore: global.firstEnvironment?.restore == true)
        firstUseStage = .review
    }

    private func continueFirstUseAfterPreparation() {
        guard canCreateAccount, runtimes.isEmpty else { return }
        guard let draft = global.firstEnvironment, draft.confirmed else {
            // Older releases could leave a paused download without an environment draft.
            // Once preparation finishes, collect the user's intent on the guide again.
            if global.firstEnvironment == nil, firstUseStage == .progress { firstUseStage = .welcome }
            return
        }
        if !draft.restore && draft.network == .fixedNode && firstWizard.phase != .passed {
            firstUseStage = .configure
            return
        }
        // Keep the draft and guide until an account has actually been created.
        firstUseStage = .review
        if draft.restore {
            restoreBackup()
        } else {
            sheet = .firstAccount
            if firstWizard.createsWithoutNode { firstWizard.createWithoutNode() }
            else { firstWizard.apply() }
        }
    }

    var accountsPreventRuntimeUpdate: Bool {
        runtimes.contains { $0.vmState != .stopped || $0.operation != nil }
    }

    func startRuntimePreparation() {
        guard !isQuitting, !baseSetup.isWorking, !claudeCache.isWorking else { return }
        guard !accountsPreventRuntimeUpdate else { showToast("请先停止所有账号，再准备运行环境"); return }
        baseSetup.start()
    }

    func updateBase() {
        guard !accountsPreventRuntimeUpdate else { showToast("请先停止所有账号，再更新运行环境"); return }
        sheet = .baseSetup
        startRuntimePreparation()
    }

    func setupFinished(_ ok: Bool) {
        baseInfo = store.baseInfo
        refreshDiskUsage()
        guard ok, !isQuitting else { return }
        if sheet?.id == Sheet.baseSetup.id { sheet = nil }
        showToast("运行环境已就绪")
        continueFirstUseAfterPreparation()
    }

    /// 下载 / 重试 / 检查更新: fetches the latest Claude Code over the Mac's own network.
    func downloadClaudeCode() {
        guard !baseNeedsSetup, !baseSetup.isWorking, !claudeCache.isWorking else { return }
        claudeCache.clearError()
        let before = claudeCache.installedVersion
        claudeCache.ensureLatest(forceCheck: true) { [weak self] ok in
            self?.claudeCodeFinished(ok, before: before)
        }
    }

    func cancelClaudeCode() { claudeCache.cancel() }

    private func claudeCodeFinished(_ ok: Bool, before: String?) {
        guard ok, let version = claudeCache.installedVersion else { return } // failed / cancelled: the UI shows the state
        if before == nil {
            showToast("Claude Code 已就绪（%@），所有账号共用", arguments: [String(describing: (version))])
        } else if before != version {
            showToast("Claude Code 已更新到 %@", arguments: [String(describing: (version))])
        } else {
            showToast("Claude Code 已是最新（%@）", arguments: [String(describing: (version))])
        }
    }

    // MARK: cch CLI

    func refreshCLI() { cliStatus = CLIInstaller.current.status }

    /// Installs both CLI links and repairs administrator installs in place.
    func installCLI() {
        let inst = CLIInstaller.current
        if case .stale(let at) = inst.status, at == CLIInstaller.systemLink,
           access("/usr/local/bin", W_OK) != 0 {
            installCLIAsAdmin()
            return
        }
        do {
            let at = try inst.install()
            refreshCLI()
            showToast("已安装 cch → %@", arguments: [String(describing: (at))])
        } catch {
            refreshCLI()
            showToast("%@", arguments: [String(describing: (error))])
        }
    }

    /// /usr/local/bin through the administrator prompt (when it is not writable for this user).
    func installCLIAsAdmin() {
        guard let bundled = CLIInstaller.current.bundled else { showToast("只有从 cchouse.app 运行时才能安装 cch"); return }
        do {
            try CLIInstaller.runPrivileged(link: bundled)
            refreshCLI()
            showToast("已安装 cch → %@", arguments: [String(describing: (CLIInstaller.systemLink))])
        } catch { refreshCLI(); showToast("%@", arguments: [String(describing: (error))]) }
    }

    func uninstallCLI() {
        let left = CLIInstaller.current.uninstall()
        if !Set(left).isDisjoint(with: [CLIInstaller.systemLink, CLIInstaller.systemClaudeLink]) {
            do { try CLIInstaller.runPrivileged(link: nil) } catch { refreshCLI(); showToast("%@", arguments: [String(describing: (error))]); return }
        }
        refreshCLI()
        showToast("已移除 cch 命令行工具")
    }

    // MARK: tabs & power

    /// Browser/terminal on a stopped account boots it first (design: 正在启动 …).
    /// `byUser: false` for app-initiated switches (they must not count as a clipboard gesture).
    func setTab(_ t: Tab, byUser: Bool = true) {
        guard !isQuitting else { return }
        if t != .overview, let rt = selected, !lifecycleAllowed(rt) { return }
        tab = t
        imeVisible = false
        guard let rt = selected else { return }
        if byUser { noteUserGesture(rt) }
        // A pending fixed node would only be refused: its page asks for the node instead (绑定节点).
        if t != .overview, rt.vmState == .stopped, rt.lifecycleRefusal == nil, !NodeWizard.needsBinding(rt) { rt.start() }
        if t == .terminal, rt.vmState == .running { rt.terminal.ensureOpen(cwd: rt.terminal.cwd ?? Self.defaultTerminalCwd(rt.config, isSamePathMounted: rt.isSamePathMounted)) }
        if t == .browser, let v = rt.vmView { DispatchQueue.main.async { v.window?.makeFirstResponder(v) } }
    }

    /// 视图 ⌘1–⌘3: needs a selected account and no open sheet; 浏览器 / 终端 also need an account that admits work.
    /// The tab actually on screen: an account operation pins the workspace to 概览.
    nonisolated static func visibleTab(_ tab: Tab, lifecycleRefusal: String?) -> Tab {
        lifecycleRefusal == nil ? tab : .overview
    }

    nonisolated static func canSelectTab(_ tab: Tab, hasAccount: Bool, lifecycleRefusal: String?, sheetOpen: Bool) -> Bool {
        hasAccount && !sheetOpen && (tab == .overview || lifecycleRefusal == nil)
    }

    /// 升级环境 owns the VM until it finishes (or a failed rollback blocked the account): every
    /// lifecycle change (start/stop/restart/delete/reset/node) is refused with a toast instead.
    func lifecycleAllowed(_ rt: AccountRuntime) -> Bool {
        guard let refusal = rt.lifecycleRefusal else { return true }
        showToast(refusal)
        return false
    }

    func powerToggle(_ rt: AccountRuntime) {
        guard lifecycleAllowed(rt) else { return }
        switch rt.vmState {
        case .running, .starting:
            if rt.hasActiveTerminal { dialog = .shutdown(rt) } else { shutdown(rt) }
        case .stopped:
            rt.start { [weak self] r in
                if case .success = r { self?.showToast("%@ 已就绪", arguments: [String(describing: (rt.config.displayName))]) }
            }
        case .stopping:
            break
        }
    }

    func shutdown(_ rt: AccountRuntime) {
        guard lifecycleAllowed(rt) else { return }
        rt.stop { [weak self] in self?.showToast("%@ 已关机", arguments: [String(describing: (rt.config.displayName))]) }
    }

    func restart(_ rt: AccountRuntime) {
        guard lifecycleAllowed(rt) else { return }
        let label = "正在重启 \(rt.config.displayName)…"
        rt.runStoppedOperation(.restart, onFailure: { [weak self] error in
            self?.dialog = .error("重启失败：\(error)")
        }) { [weak self, weak rt] _ in
            guard let self, let rt, !self.isQuitting else { return }
            rt.start(bootText: label) { [weak self, weak rt] result in
                guard let self, let rt, !self.isQuitting else { return }
                switch result {
                case .success: self.showToast("%@ 已重启", arguments: [String(describing: (rt.config.displayName))])
                case .failure(is AccountRuntime.GuestStartupTimeout): break
                case .failure(let error): self.dialog = .error("重启失败：\(error)")
                }
            }
        }
        if rt.operation?.kind == .restart, rt.vmState == .stopping { rt.bootText = label }
    }

    static func defaultTerminalCwd(_ config: AccountConfig, isSamePathMounted: (String) -> Bool = { _ in true }) -> String? {
        guard let folder = config.sharedFolders.first else { return nil }
        if config.samePath, config.sharedFolders.count == 1, isSamePathMounted(folder.shareName) {
            return folder.hostPath
        }
        return config.shareRoot
    }

    func projectGuestPath(_ folder: AccountConfig.SharedFolder, in rt: AccountRuntime) -> String {
        guard rt.config.samePath else { return folder.guestMount }
        #if DEBUG
        if let path = previewGuestSamePath(folder) { return path }
        #endif
        return folder.hostPath
    }

    #if DEBUG
    func previewGuestSamePath(_ folder: AccountConfig.SharedFolder) -> String? {
        guard isUIPreviewMode else { return nil }
        let prefix = store.paths.root.resolvingSymlinksInPath().path + "/demo-projects/"
        let resolved = URL(fileURLWithPath: folder.hostPath).resolvingSymlinksInPath().path
        guard resolved.hasPrefix(prefix) else { return nil }
        return "/Users/example/projects/" + resolved.dropFirst(prefix.count)
    }
    #endif

    // MARK: accounts

    func added(_ config: AccountConfig) -> AccountRuntime {
        let rt = AccountRuntime(config: config, store: store, legacyClipboardDisabled: !global.clipboardSync)
        wire(rt)
        runtimes.append(rt)
        selectedID = rt.id
        clearFirstUseDraftAfterAccountAdded()
        normalizeDefault()
        return rt
    }

    private func clearFirstUseDraftAfterAccountAdded() {
        guard !runtimes.isEmpty, global.firstEnvironment != nil else { return }
        global.firstEnvironment = nil
        store.saveState(global)
    }

    // MARK: default account (`cch claude`)

    /// ★默认 / 设为默认 only matter to `cch claude`: shown with 2+ accounts and the `cch` command installed.
    var showsDefaultControls: Bool { Self.showsDefaultControls(accounts: runtimes.count, cliInstalled: cliInstalled) }
    nonisolated static func showsDefaultControls(accounts: Int, cliInstalled: Bool) -> Bool { accounts >= 2 && cliInstalled }
    var cliInstalled: Bool { if case .installed = cliStatus { return true }; return false }

    var defaultID: AccountID? { global.defaultAccount.flatMap { id in runtime(id)?.id } }
    func isDefault(_ rt: AccountRuntime) -> Bool { defaultID == rt.id }

    /// UI entry points: a failed write is shown, never toasted as success.
    func setDefault(_ rt: AccountRuntime, toast: Bool = true) {
        do {
            try setDefaultAccount(rt)
            if toast { showToast("已将 %@ 设为默认账号（cch claude）", arguments: [String(describing: (rt.config.displayName))]) }
        } catch {
            dialog = .error("设为默认账号失败：\(error)")
        }
    }

    /// `cch use` / UI: persists first; memory changes only after state.json was written.
    func setDefaultAccount(_ rt: AccountRuntime) throws {
        guard !isQuitting else { throw RuntimeError("cchouse 正在退出") }
        guard runtime(rt.id) != nil else { throw AccountStore.StoreError.notFound(rt.id) }
        if try Self.commitDefault(rt.id, state: &global, store: store) { anyChange.send() }
    }

    /// Writes `default_account = id` to state.json, then (only on success) updates `state`. Returns whether it changed.
    nonisolated static func commitDefault(_ id: AccountID, state: inout GlobalState, store: AccountStore) throws -> Bool {
        // Skip only when memory *and* state.json already agree: an auto-default that failed to persist
        // must not make `cch use <same id>` report success without writing.
        guard state.defaultAccount != id || store.loadState().defaultAccount != id else { return false }
        var next = state
        next.defaultAccount = id
        try store.writeState(next)
        state = next
        return true
    }

    /// Keeps `default_account` pointing at an existing account: the first account becomes the default,
    /// and deleting the default hands it to the first remaining one.
    private func normalizeDefault() {
        let want = defaultID ?? runtimes.first?.id
        guard want != global.defaultAccount else { return }
        global.defaultAccount = want
        store.saveState(global)
    }

    func delete(_ rt: AccountRuntime) {
        guard lifecycleAllowed(rt) else { return }
        let name = rt.config.displayName
        rt.runStoppedOperation(.delete, onFailure: { [weak self] error in
            self?.dialog = .error("删除失败：\(error.localizedDescription)")
        }) { [weak self, weak rt] owner in
            guard let self, let rt else { return }
            var cleanupError: AccountStore.StoreError?
            do { try self.store.delete(rt.id, owner: owner) }
            catch let error as AccountStore.StoreError {
                guard case .deleteCleanup = error else { throw error }
                cleanupError = error
            }
            rt.finishOperation(owner)
            self.runtimes.removeAll { $0.id == rt.id }
            self.bag[rt.id] = nil
            if self.selectedID == rt.id { self.selectedID = self.runtimes.first?.id }
            self.normalizeDefault()
            self.tab = .overview
            if self.runtimes.isEmpty, self.recoveryAccountIDs.isEmpty {
                self.global.firstEnvironment = nil
                self.store.saveState(self.global)
                self.firstWizard = self.makeFirstWizard()
                self.firstUseStage = .welcome
            }
            if let cleanupError { self.dialog = .error(String(describing: cleanupError)) }
            else { self.showToast("已删除 %@", arguments: [String(describing: (name))]) }
        }
    }

    func reset(_ rt: AccountRuntime) {
        guard lifecycleAllowed(rt), baseAvailable, !baseSetup.isWorking else { return }
        let reportFailure: (Error) -> Void = { [weak self] error in
            self?.showAccountRecoveryError(rt.id, message: "重置失败：\(error)")
        }
        rt.runStoppedOperation(.reset, onFailure: reportFailure) { [weak self, weak rt] owner in
            guard let self, let rt else { return }
            Task {
                do { try await rt.resetDisks(owner: owner) }
                catch {
                    guard rt.operation == owner else { return }
                    rt.finishOperation(owner)
                    reportFailure(error)
                    return
                }
                guard !self.isQuitting, rt.operation == owner else { return }
                self.tab = .overview
                rt.start(owner: owner) { [weak self = self, weak rt = rt] result in
                    guard let rt, rt.operation == owner else { return }
                    rt.finishOperation(owner)
                    switch result {
                    case .success, .failure(is AccountRuntime.GuestStartupTimeout):
                        self?.showToast("%@ 已重置", arguments: [String(describing: (rt.config.displayName))])
                    case .failure(let error): self?.dialog = .error("已重置，启动失败：\(error)")
                    }
                }
            }
        }
    }

    func revealRecoveryAccounts() {
        let locations = Set(recoveryAccountIDs.map { store.recoveryLocation(for: $0) })
        if locations.isEmpty { NSWorkspace.shared.open(store.paths.accountsDir) }
        else { locations.forEach { NSWorkspace.shared.open($0) } }
    }

    private func showAccountRecoveryError(_ id: AccountID, message: String) {
        if store.transactionPending(id) {
            recoveryAccountIDs = [id]
            dialog = .recoveryError(message)
        } else { dialog = .error(message) }
    }

    // MARK: diagnostics

    func exportDiagnostics() {
        let states = runtimes.map { rt in
            DiagnosticsExporter.AccountState(config: rt.config, vmState: "\(rt.vmState)", netConnected: rt.netConnected,
                                             lastError: rt.lastError, claudeLoggedIn: rt.claude?.loggedIn, claudePlan: rt.claude?.plan)
        }
        maintenance.exportDiagnostics(accounts: states, secretStore: store.secrets.kind, window: AppDelegate.shared?.window)
    }

    func refreshDiskUsage() {
        maintenance.refreshUsage(accounts: runtimes.map { ($0.id, $0.config.displayName) })
    }

    // MARK: folders

    /// 「＋ 添加」: straight to the native folder chooser; the alias is generated (unique among the account's
    /// folders) and the folder is added — sensitive locations still stop at the confirmation alert.
    func pickFolder(for rt: AccountRuntime) {
        chooseFolder(for: rt, in: nil) { [weak self, weak rt] snap in
            guard let self, let rt, let snap else { return }
            let alias = FolderPolicy.shareName(for: snap.realPath, existing: rt.config.sharedFolders.map(\.shareName))
            self.confirmFolder(snap, alias: alias, to: rt)
        }
    }

    static let folderChooserAccessMessage = "账号环境可读写所选文件夹。"

    /// The native folder chooser behind 「＋ 添加」. Returns what the user picked (real path +
    /// identity); every later step re-checks against it. Blocking locations are refused right here.
    func chooseFolder(for rt: AccountRuntime, in window: NSWindow?, completion: @escaping (FolderSnapshot?) -> Void) {
        guard lifecycleAllowed(rt) else { completion(nil); return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = InterfaceTranslation.current("添加")
        panel.message = InterfaceTranslation.currentFormat("添加到 %@", arguments: [rt.config.displayName]) + "\n" + InterfaceTranslation.current(Self.folderChooserAccessMessage)
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self, resp == .OK, let url = panel.url else { completion(nil); return }
            do {
                let snap = try FolderPolicy.inspect(url.path)
                if let w = FolderPolicy.warning(for: snap, dataRoot: self.store.paths.root.path), w.isBlocking {
                    self.showToast(w.message); completion(nil); return
                }
                completion(snap)
            } catch {
                self.showToast("%@", arguments: [String(describing: (error))]); completion(nil)
            }
        }
        PanelPresenter.present(panel, over: window, completion: handle)
    }

    /// Adds the chosen folder. Sensitive locations still go through the confirmation dialog.
    /// Returns false when nothing was added (yet).
    @discardableResult
    func confirmFolder(_ snap: FolderSnapshot, alias: String, to rt: AccountRuntime) -> Bool {
        guard lifecycleAllowed(rt) else { return false }
        if !rt.config.samePath,
           rt.config.sharedFolders.contains(where: { $0.hostPath == snap.realPath && $0.identity == snap.identity }) {
            showToast("已在列表中"); return false
        }
        if let w = FolderPolicy.warning(for: snap, dataRoot: store.paths.root.path) {
            dialog = w.isBlocking ? .error(w.message) : .folderWarning(rt, snapshot: snap, warning: w, alias: alias)
            return false
        }
        return addFolder(snap, to: rt, alias: alias)
    }

    func setSamePath(_ enabled: Bool, for rt: AccountRuntime) {
        guard rt.config.samePath != enabled else { return }
        do {
            try rt.setSamePath(enabled)
            if rt.hasActiveTerminalSessions {
                showToast("同路径设置已更新；已打开的终端会话请重新 cd 或重开会话")
            }
        } catch { dialog = .error(String(describing: error)) }
    }

    private func samePathFolderChangeNotice(_ rt: AccountRuntime) -> String? {
        rt.config.samePath && rt.hasActiveTerminalSessions
            ? "共享文件夹已更新；已打开的终端会话请重新 cd 或重开会话" : nil
    }

    func notifySamePathFolderChange(_ rt: AccountRuntime) {
        if let message = samePathFolderChangeNotice(rt) { showToast(message) }
    }

    @discardableResult
    func addFolder(_ snap: FolderSnapshot, to rt: AccountRuntime, sensitiveAck: Bool = false, alias: String? = nil) -> Bool {
        if rt.config.samePath, let issue = SamePathPolicy.validateCandidate(snap.realPath, existing: rt.config.sharedFolders) {
            dialog = .error(issue.description)
            return false
        }
        do {
            let f = try rt.addFolder(snap, sensitiveAck: sensitiveAck, alias: alias)
            if let notice = samePathFolderChangeNotice(rt) { showToast(notice) }
            else { showToast("已添加 %@", arguments: [FolderPolicy.guestDisplay(projectGuestPath(f, in: rt))]) }
            return true
        } catch {
            dialog = .error("添加失败：\(error)")
            return false
        }
    }

    func removeFolder(_ folder: AccountConfig.SharedFolder, from rt: AccountRuntime) {
        let before = rt.config.sharedFolders
        guard let idx = before.firstIndex(of: folder) else { return }
        var after = before
        after.remove(at: idx)
        do { try rt.setFolders(after) } catch { dialog = .error("移除失败"); return }
        let notice = samePathFolderChangeNotice(rt)
        showToast(notice ?? "已移除 %@", arguments: notice == nil ? [folder.shareName] : [], undo: { [weak self, weak rt] in
            guard let rt else { return }
            var restored = rt.config.sharedFolders
            restored.insert(folder, at: min(idx, restored.count))
            do {
                try rt.setFolders(restored)
                self?.showToast(self?.samePathFolderChangeNotice(rt) ?? "已撤销")
            } catch {
                self?.dialog = .error("撤销失败：\(error)")
            }
        })
    }

    // MARK: toast

    func showToast(_ message: String, arguments: [String] = [], undo: (() -> Void)? = nil, duration: TimeInterval? = nil) {
        toast = Toast(message: InterfaceTranslation.format(message, arguments: arguments), undo: undo, localizationKey: message, arguments: arguments)
        toastTimer?.invalidate()
        toastTimer = mainTimer(withTimeInterval: duration ?? (undo == nil ? 2.2 : 4.5), repeats: false) { [weak self] _ in
            self?.toast = nil
        }
    }

    // MARK: clipboard bridge (vsock only, foreground account only)

    private func context(for rt: AccountRuntime) -> ClipboardPolicy.Context {
        ClipboardPolicy.Context(syncEnabled: rt.clipboardSyncEnabled,
                                appActive: NSApp.isActive,
                                windowKey: AppDelegate.shared?.window?.isKeyWindow ?? false,
                                isSelectedAccount: selectedID == rt.id,
                                browserVisible: tab == .browser)
    }

    /// Host → guest when the pasteboard changed since the last push. Completion always runs.
    /// Suspended after a programmatic focus (oauth_url, terminal link) until `noteUserGesture`.
    func pushHostClipboard(to rt: AccountRuntime, completion: (() -> Void)?) {
        guard rt.lifecycleRefusal == nil else { completion?(); return }
        sendHostClipboard(to: rt, context: context(for: rt), pasteboard: .general, completion: completion)
    }

    func sendHostClipboard(to rt: AccountRuntime, context: ClipboardPolicy.Context, pasteboard: NSPasteboard,
                           completion: (() -> Void)?) {
        let changeCount = pasteboard.changeCount
        let readText = { self.hostClipboardText(from: pasteboard, changeCount: changeCount) }
        switch clipboard.hostPush(for: rt.id, context: context, guestConnected: rt.guest.isConnected,
                                  changeCount: changeCount, text: readText) {
        case .none:
            // This pasteboard state is already on its way (focus push, timer tick): a ⌘V must not overtake it.
            if let completion, hostPushWaiters[rt.id]?[changeCount] != nil {
                hostPushWaiters[rt.id]?[changeCount]?.append(completion)
            } else {
                completion?()
            }
        case .tooLarge:
            showToast("剪贴板内容编码后超过 1 MiB，未同步到账号环境"); completion?()
        case .send(let req):
            let id = rt.id
            hostPushWaiters[id, default: [:]][changeCount, default: []] += completion.map { [$0] } ?? []
            rt.guest.send(req, timeout: 2) { [weak self] result in
                guard let self else { completion?(); return }
                if case .failure = result { self.clipboard.hostPushFailed(for: id, changeCount: changeCount) }
                let waiters = self.hostPushWaiters[id]?.removeValue(forKey: changeCount) ?? []
                if self.hostPushWaiters[id]?.isEmpty == true { self.hostPushWaiters.removeValue(forKey: id) }
                waiters.forEach { $0() }
            }
        }
    }

    private func hostClipboardText(from pasteboard: NSPasteboard, changeCount: Int) -> String? {
        guard let types = pasteboard.types else { return nil }
        let marker = BackupPassphraseClipboard.marker
        let text: String?
        if types.contains(marker) {
            // The board-wide string would concatenate marked and unmarked items.
            guard let items = pasteboard.pasteboardItems else { return nil }
            text = items.filter { !$0.types.contains(marker) }
                .compactMap { $0.string(forType: .string) }
                .joined(separator: "\n")
        } else {
            text = pasteboard.string(forType: .string)
        }
        // Another app can replace the pasteboard between inspecting its types and reading the text.
        guard pasteboard.changeCount == changeCount else { return nil }
        return text
    }

    /// A real user click / key in `rt`'s browser view (GuestDisplayView), or a user tab choice.
    func noteUserGesture(_ rt: AccountRuntime) {
        clipboard.userGesture(rt.id)
        if clipboardPaused.contains(rt.id) { clipboardPaused.remove(rt.id) }
    }

    /// The app focused `rt`'s browser on its own: suspend host→guest clipboard until the user acts.
    private func programmaticFocus(_ rt: AccountRuntime) {
        clipboard.programmaticFocus(rt.id)
        clipboardPaused.insert(rt.id)
    }

    private func clipboardTick() {
        guard NSApp.isActive, tab == .browser, let rt = selected, rt.vmState == .running else { return }
        pushHostClipboard(to: rt, completion: nil)
    }

    private func guestEvent(_ rt: AccountRuntime, _ e: GuestProtocol.Event) {
        switch e {
        case .clipboardChanged(let text):
            guard ClipboardPolicy.mayExchange(context(for: rt)), ClipboardPolicy.fits(text) else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            clipboard.guestWrote(rt.id, changeCount: pb.changeCount) // don't echo it back
        case .oauthURL:
            // cch-guestd already opened the URL in guest Chromium; bring that browser forward — as a
            // programmatic focus, so the host clipboard is not pushed until the user acts in it.
            programmaticFocus(rt)
            AppDelegate.shared?.showMainWindow()
            selectedID = rt.id
            oauthPending = rt.id
            setTab(.browser, byUser: false)
            watchOAuth(rt)
        case .guiReady, .imeState, .unknown:
            break
        }
    }

    /// Returns to the terminal once `claude_status` reports a login.
    private func watchOAuth(_ rt: AccountRuntime) {
        oauthTimer?.invalidate()
        let started = Date()
        oauthTimer = mainTimer(withTimeInterval: 3, repeats: true) { [weak self] t in
            guard let self, self.oauthPending == rt.id else { t.invalidate(); return }
            guard Date().timeIntervalSince(started) < 600 else {
                t.invalidate()
                self.oauthPending = nil
                self.showToast("%@ 的登录等待已超时，可在终端重新运行 claude 登录", arguments: [String(describing: (rt.config.displayName))])
                return
            }
            rt.guest.send(.claudeStatus) { r in
                guard case .success(let body) = r, ClaudeStatus(body: body).loggedIn, self.oauthPending == rt.id else { return }
                t.invalidate()
                rt.refreshClaudeStatus()
                self.oauthPending = nil
                self.setTab(.terminal, byUser: false)
                self.showToast("%@ 已登录", arguments: [String(describing: (rt.config.displayName))])
            }
        }
    }

    /// 「在终端中登录」 starts `claude` in a new terminal. An existing or connecting terminal
    /// may have a foreground task, so bring it back and let the user start login by hand (#17).
    func loginInTerminal(_ rt: AccountRuntime) {
        guard !isQuitting, lifecycleAllowed(rt) else { return }
        selectedID = rt.id
        if rt.terminal.queueCommandForNewSession("claude") {
            setTab(.terminal)
            return
        }
        tab = .terminal
        imeVisible = false
        noteUserGesture(rt)
        showToast("如有任务在运行，请先结束，再输入 claude 登录", duration: 6)
    }

    /// Login banner 「取消」 (Issue #12): stop waiting, go back to that account's terminal if it is the one
    /// on screen (never booting it), and say how to start over.
    func cancelOAuth() {
        let id = oauthPending
        oauthPending = nil
        oauthTimer?.invalidate()
        oauthTimer = nil
        guard let id else { return }
        if selectedID == id, tab != .terminal {
            if selected?.vmState == .running { setTab(.terminal, byUser: false) } else { tab = .terminal; imeVisible = false }
        }
        if selectedID == id, selected?.terminal.isLive == true {
            showToast("已取消登录。若终端仍在等待授权码，按 Ctrl+C，再输入 claude 重试", duration: 6)
        } else {
            showToast("已取消本次登录授权，可在终端重新运行 claude 发起登录")
        }
    }

    /// Links clicked in the built-in terminal open in the guest browser.
    /// The link comes from guest output, so this is a programmatic focus for clipboard purposes.
    func showGuestBrowser(for rt: AccountRuntime) {
        guard rt.lifecycleRefusal == nil else { return }
        programmaticFocus(rt)
        selectedID = rt.id
        setTab(.browser, byUser: false)
    }

    // MARK: IME bar (⌘⇧I)

    func toggleIME() {
        guard tab == .browser, selected?.vmState == .running else { return }
        if imeVisible {
            closeIME()
        } else {
            imeVisible = true
        }
    }

    func closeIME() {
        imeVisible = false
        if tab == .browser, let v = selected?.vmView {
            v.window?.makeFirstResponder(v)
        }
    }

    func sendIME(_ text: String) {
        guard let rt = selected, rt.lifecycleRefusal == nil, !text.isEmpty else { return }
        imeVisible = false
        rt.guest.send(.pasteText(text)) { [weak self] r in
            guard let self, self.selected === rt, self.tab == .browser, rt.lifecycleRefusal == nil else { return }
            if case .failure(let e) = r { self.showToast("输入失败：%@", arguments: [String(describing: (e))]) }
            if let v = rt.vmView { v.window?.makeFirstResponder(v) }
        }
    }

    // MARK: prefs & quit

    func setTier(_ t: SizeTier) { global.defaultTier = t; store.saveState(global) }

    func stopAll(completion: @escaping () -> Void) {
        if quitFinished { completion(); return }
        quitWaiters.append(completion)
        guard !isQuitting else { return }
        store.closeAccountWrites()
        isQuitting = true
        baseSetup.stop()
        claudeCache.cancel()
        netWatcher.stop()
        tab = .overview
        runtimes.forEach { $0.closeAdmission() }
        if let control {
            control.drainForShutdown { self.stopAllVMs() }
        } else {
            stopAllVMs()
        }
    }

    private func stopAllVMs() {
        let live = runtimes.filter { $0.vmState != .stopped || $0.operation != nil }
        var remaining = live.count
        if remaining == 0 { finishQuit() }
        for rt in live {
            rt.stop(force: true) {
                remaining -= 1
                if remaining == 0 { self.finishQuit() }
            }
        }
    }

    private func finishQuit() {
        guard baseSetup.isWorking else { completeQuit(); return }
        Task {
            await baseSetup.waitUntilStopped()
            completeQuit()
        }
    }

    private func completeQuit() {
        guard !quitFinished else { return }
        shutdownControl()
        quitFinished = true
        let waiters = quitWaiters
        quitWaiters.removeAll()
        waiters.forEach { $0() }
    }

    /// Tray 「N 个账号在线」: running and connected; host_direct counts, offline (`.offline` phase) does not.
    var onlineCount: Int { runtimes.filter { $0.phase == .online }.count }
    var firstDisconnected: AccountRuntime? { runtimes.first { $0.showsDisconnect } }

}

/// Every account's host revocation handle, for the network watcher queue (#135).
final class HostRevocationRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var handles: [HostRevocationHandle] = []
    private var latest: HostPathChange?

    /// Accounts added later start from the latest host path epoch, not from zero.
    func replace(_ handles: [HostRevocationHandle]) {
        lock.withLock {
            self.handles = handles
            guard let latest else { return }
            let current = HostPathChange(epoch: latest.epoch, usable: latest.usable, revokes: false)
            handles.forEach { $0.hostPathChanged(current) }
        }
    }

    /// Watcher queue. Held across the handles so a concurrent `replace` cannot miss this event.
    func hostPathChanged(_ change: HostPathChange) {
        lock.withLock {
            latest = change
            handles.forEach { $0.hostPathChanged(change) }
        }
    }
}

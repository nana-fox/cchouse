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
    }

    struct Toast: Identifiable, Equatable {
        let id = UUID()
        var message: String
        var undo: (() -> Void)?
        static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
    }

    enum Dialog: Identifiable {
        case shutdown(AccountRuntime)
        case reset(AccountRuntime)
        /// 升级环境（保留登录态）.
        case upgrade(AccountRuntime, AccountStore.UpgradeTarget)
        case delete(AccountRuntime)
        case folderWarning(AccountRuntime, snapshot: FolderSnapshot, warning: FolderPolicy.Warning, alias: String?)
        case error(String)
        case recoveryError(String)

        var id: String {
            switch self {
            case .shutdown(let r): return "shutdown-\(r.id)"
            case .reset(let r): return "reset-\(r.id)"
            case .upgrade(let r, _): return "upgrade-\(r.id)"
            case .delete(let r): return "delete-\(r.id)"
            case .folderWarning(let r, let p, _, _): return "warn-\(r.id)-\(p.realPath)"
            case .error(let m): return "error-\(m)"
            case .recoveryError: return "recovery-error"
            }
        }
    }

    enum Sheet: Identifiable {
        case newAccount(prefill: String?)
        /// 更换 / 配置 / 升级 node (the wizard picks its flavor from the account's network mode).
        case replaceNode(AccountRuntime)
        case preferences
        /// 获取 / 更新系统底包 (download or import).
        case baseSetup
        case claudeSetup
        var id: String {
            switch self {
            case .newAccount: return "new"
            case .replaceNode(let r): return "replace-\(r.id)"
            case .preferences: return "prefs"
            case .baseSetup: return "base"
            case .claudeSetup: return "claude-setup"
            }
        }
    }

    @Published private(set) var runtimes: [AccountRuntime] = []
    @Published var selectedID: AccountID? { didSet { if oldValue != selectedID { selectionChanged() } } }
    @Published var tab: Tab = .overview
    @Published var oauthPending: AccountID?
    /// Accounts whose host→guest clipboard is suspended after a programmatic focus (UI hint).
    @Published private(set) var clipboardPaused: Set<AccountID> = []
    @Published var imeVisible = false
    @Published var toast: Toast?
    @Published var dialog: Dialog? {
        didSet { if dialog == nil { resumeClaudeStartupAfterDismissal() } }
    }
    @Published var sheet: Sheet? {
        didSet {
            // Changing the node restarts / re-arms the VM: not while 升级环境 owns it.
            if case .replaceNode(let rt)? = sheet, !lifecycleAllowed(rt) { sheet = nil }
            if sheet == nil { resumeClaudeStartupAfterDismissal() }
        }
    }
    @Published var global: GlobalState
    @Published private(set) var baseAvailable: Bool
    /// Base present but missing a capability this app needs (pre-M2a image): offer an update.
    @Published private(set) var baseOutdated: Bool
    /// `manifest.json` version of the installed base (nil when absent / unreadable).
    @Published private(set) var baseVersion: String?
    /// The runtime environment built into this app (Info.plist) is newer than the installed one (P0-8).
    @Published private(set) var baseUpdateAvailable = false
    /// 获取系统底包 (download / import) — shared by the main onboarding page and the sheet.
    private(set) var baseSetup: BaseSetup!
    /// Installed base identity, for 「升级环境」 offers (BaseUpgradePolicy).
    @Published private(set) var baseInfo: BaseUpgradePolicy.Base
    /// 检查更新 / 诊断包 / 磁盘占用.
    let maintenance: MaintenanceCenter
    private var didCheckClaudeAtFirstWindow = false
    private var claudeStartupPending = false
    private var startupRecoveryToastPending = false
    /// Claude Code downloaded once on the Mac (host network) and shared by every account.
    let claudeCache: ClaudeCache
    /// 「稍后在偏好设置中下载」: the main page stops asking for Claude Code until the next launch.
    @Published private(set) var claudeSetupDeferred = false
    private let netWatcher = HostNetworkWatcher()
    private var upgrades: [AccountID: UpgradeMigration] = [:]
    private var resetMediaTasks: [AccountID: Task<Void, Never>] = [:]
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
    private var oauthTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    /// Fires whenever any runtime changes (menu bar extra, sidebar dots).
    let anyChange = PassthroughSubject<Void, Never>()

    /// Throws `DataLayout.Refusal` when the data root is not ours (AppDelegate alerts and quits);
    /// a refusal that turns up later, on any write, is shown every time via `layoutRefused`.
    convenience init(paths: CCHPaths = .resolve()) throws {
        try self.init(paths: paths, secrets: nil)
    }

    init(paths: CCHPaths, secrets: SecretStore?,
         makeClaudeCache: ((CCHPaths) -> ClaudeCache)? = nil) throws {
        store = AccountStore(paths: paths, secrets: secrets)
        try store.prepareDirectories()
        // Only the instance holding run/app.lock may reap: a second copy must never kill a live
        // instance's Xray children (it throws InstanceLock.Busy and AppDelegate quits).
        instanceLock = try InstanceLock.acquire(paths.runDir.appendingPathComponent("app.lock"))
        try DataLayout.migrateAfterLock(paths.root)
        // Before any account starts: kill Xray children orphaned by a crashed previous instance.
        XraySupervisor.reapOrphans(runDir: paths.runDir)
        // Same lock: half-finished base installs / downloads of a killed instance are dropped, never adopted.
        BaseInstaller.cleanLeftovers(runDir: paths.runDir)
        // An upgrade cut short (crash, force quit) goes back to the old disk, which still has the login.
        let recovery = store.recoverInterruptedUpgrades()
        global = store.loadState()
        maintenance = MaintenanceCenter(paths: paths)
        claudeCache = makeClaudeCache?(paths) ?? ClaudeCache(paths: paths)
        baseInfo = store.baseInfo
        baseAvailable = store.baseAvailable
        baseOutdated = Self.outdated(store)
        baseVersion = Self.version(store)
        baseUpdateAvailable = Self.officialUpdate(store)
        var loaded = store.loadAllReporting()
        var clipboardMigrationError: Error?
        do { global = try store.migrateClipboardOptOut(global, accounts: &loaded) }
        catch { clipboardMigrationError = error }
        let legacyClipboardDisabled = !global.clipboardSync
        runtimes = loaded.configs.map { AccountRuntime(config: $0, store: store, legacyClipboardDisabled: legacyClipboardDisabled) }
        runtimes.forEach(wire)
        selectedID = global.selectedAccount.flatMap { id in runtimes.first { $0.id == id }?.id } ?? runtimes.first?.id
        AppModel.shared = self
        baseSetup = BaseSetup(store: store) { [weak self] release in self?.baseInstalled(release) }
        // 「+ 新建账号」 and the menu follow the download / install state (canCreateAccount).
        baseSetupSink = baseSetup.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        normalizeDefault()
        store.onLayoutRefusal = { [weak self] r in self?.layoutRefused(r) }
        var recovered: [String] = []
        if !recovery.bindingRecovered.isEmpty {
            recovered.append("已处理上次中断的节点绑定："
                             + recovery.bindingRecovered.map(\.rawValue).joined(separator: "、"))
        }
        if !recovery.bindingFailed.isEmpty {
            recovered.append("以下账号的节点绑定恢复失败，暂不加载：\n"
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
        if !recovery.rolledBack.isEmpty {
            recovered.append("上次「升级环境」没有完成，已自动恢复到升级前："
                             + recovery.rolledBack.map(\.rawValue).joined(separator: "、"))
        }
        if !recovery.completed.isEmpty {
            recovered.append("上次「升级环境」已完成收尾：" + recovery.completed.map(\.rawValue).joined(separator: "、"))
        }
        if !recovery.failed.isEmpty {
            // These accounts stay marked and are not loaded (a half-swapped disk is never booted).
            recovered.append("以下账号的升级回滚需要处理，暂不加载：\n"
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
            startupRecoveryToastPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self else { return }
                let duration: TimeInterval = 6
                self.showToast(informational.joined(separator: "；"), duration: duration)
                DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
                    self?.startupRecoveryToastPending = false
                    self?.resumeClaudeStartup()
                }
            }
        }
        NSLog("cchouse: data \(paths.root.path); node secrets: \(store.secrets.kind.label)")
        let server = ControlServer(path: paths.controlSocket, model: self)
        do { try server.start(); control = server } catch { NSLog("cchouse: control.sock: \(error)") }
        clipboardTimer = mainTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.clipboardTick() }
        // A VM that slept with the Mac resumes with a stale clock: re-sync every running guest on wake.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                         object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.runtimes.forEach { $0.syncGuestClock() } }
        }
        // Wi-Fi ↔ wired etc.: running fixed-node accounts rebuild their upstream through the same node.
        netWatcher.onChange = { [weak self] in
            self?.runtimes.forEach { $0.hostNetworkChanged() }
        }
        netWatcher.start()
        maintenanceSink = maintenance.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        claudeSink = claudeCache.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        claudeCache.refresh()
    }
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
        rt.onGuestEvent = { [weak self] rt, e in self?.guestEvent(rt, e) }
        bag[rt.id] = rt.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.anyChange.send() }
        }
    }

    private func selectionChanged() {
        imeVisible = false
        if tab != .overview, selected?.lifecycleRefusal != nil { tab = .overview }
        global.selectedAccount = selectedID
        store.saveState(global)
        anyChange.send()
    }

    func refreshBase() {
        baseInfo = store.baseInfo
        baseAvailable = store.baseAvailable
        baseOutdated = Self.outdated(store)
        baseVersion = Self.version(store)
        baseUpdateAvailable = Self.officialUpdate(store)
    }

    /// The main window shows 「准备运行环境」 instead of the welcome card.
    var baseNeedsSetup: Bool { !baseAvailable || baseOutdated }

    /// The main page asks for Claude Code (step 2): only once the runtime environment is usable — an old one
    /// is updated first, never skipped — and not after 「稍后在偏好设置中下载」 (docs/ux/README.md §2).
    var claudeNeedsSetup: Bool { Self.claudeNeedsSetup(baseAvailable: baseAvailable, baseOutdated: baseOutdated,
                                                       claudeInstalled: claudeCache.isInstalled,
                                                       claudeDeferred: claudeSetupDeferred) }
    nonisolated static func claudeNeedsSetup(baseAvailable: Bool, baseOutdated: Bool, claudeInstalled: Bool,
                                             claudeDeferred: Bool) -> Bool {
        baseAvailable && !baseOutdated && !claudeInstalled && !claudeDeferred
    }

    /// The main page (no account selected) is the setup screen: runtime first, then Claude Code.
    var showsSetupPage: Bool { baseNeedsSetup || claudeNeedsSetup }

    /// 「+ 新建账号」 / 菜单 / ⌘N: a new account clones the runtime environment, so it needs a usable one (P0-2),
    /// and nothing is created while the runtime environment or Claude Code is being prepared (docs/ux/README.md §3.3).
    var canCreateAccount: Bool {
        !isQuitting && Self.canCreateAccount(baseNeedsSetup: baseNeedsSetup, baseWorking: baseSetup?.isWorking ?? false,
                              claudeWorking: claudeCache.isWorking)
    }
    nonisolated static func canCreateAccount(baseNeedsSetup: Bool, baseWorking: Bool = false, claudeWorking: Bool = false) -> Bool {
        !baseNeedsSetup && !baseWorking && !claudeWorking
    }

    /// Opens the new-account wizard, or (no usable runtime environment yet) the runtime setup instead.
    func newAccount(prefill: String? = nil) {
        guard !isQuitting else { return }
        guard canCreateAccount else {
            AppDelegate.shared?.showMainWindow()
            sheet = baseAvailable ? .baseSetup : nil // first run: the main page itself is the setup screen
            return
        }
        sheet = .newAccount(prefill: prefill)
    }

    /// 「有新版运行环境」 → 下载更新: the runtime sheet, download started right away (official URL).
    func updateBase() {
        sheet = .baseSetup
        baseSetup.startDownload(resume: true)
    }

    private static func officialUpdate(_ store: AccountStore) -> Bool {
        store.baseAvailable && BaseFreshness.officialUpdateAvailable(
            officialSHA256: BaseSetup.officialSHA256, officialVersion: BaseSetup.officialVersion,
            installedArchiveSHA256: store.baseArchiveSHA256, installedVersion: version(store))
    }

    private static func outdated(_ store: AccountStore) -> Bool {
        store.baseAvailable && !store.baseCapabilities.isSuperset(of: BaseManifest.required)
    }

    private static func version(_ store: AccountStore) -> String? {
        guard store.baseAvailable, let d = try? Data(contentsOf: store.paths.baseManifest),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return obj["version"] as? String
    }

    private func baseInstalled(_ release: BaseManifest.Release) {
        refreshBase()
        guard !claudeCache.isInstalled else {
            if sheet?.id == Sheet.baseSetup.id { sheet = nil }
            showToast("运行环境已就绪（\(release.version)）")
            return
        }
        // Second step of the same setup: the sheet / main page stays and shows the Claude Code progress;
        // a failure stays there with a retry that never downloads the runtime environment again.
        if sheet?.id == Sheet.baseSetup.id { sheet = .claudeSetup }
        showToast("运行环境已就绪，正在下载 Claude Code…")
        downloadClaudeCode()
    }

    // MARK: Claude Code (shared, host network)

    /// Existing accounts get one check when the first window is shown. The empty window uses its setup page.
    func prepareClaudeCacheOnFirstWindow() {
        guard !didCheckClaudeAtFirstWindow else { return }
        didCheckClaudeAtFirstWindow = true
        claudeStartupPending = selected != nil && claudeNeedsSetup
        resumeClaudeStartup()
    }

    private func resumeClaudeStartupAfterDismissal() {
        guard claudeStartupPending else { return }
        // Let SwiftUI dismiss the previous presentation before presenting setup.
        DispatchQueue.main.async { [weak self] in self?.resumeClaudeStartup() }
    }

    private func resumeClaudeStartup() {
        guard claudeStartupPending, sheet == nil, dialog == nil, !startupRecoveryToastPending else { return }
        claudeStartupPending = false
        guard !isQuitting, selected != nil, claudeNeedsSetup, !baseSetup.isWorking, !claudeCache.isWorking else { return }
        sheet = .claudeSetup
        downloadClaudeCode()
    }

    /// 下载 / 重试 / 检查更新: fetches the latest Claude Code over the Mac's own network.
    func downloadClaudeCode() {
        guard !baseNeedsSetup, !claudeCache.isWorking else { return }
        claudeStartupPending = false
        claudeSetupDeferred = false
        claudeCache.clearError()
        let before = claudeCache.installedVersion
        claudeCache.ensureLatest(forceCheck: true) { [weak self] ok in
            self?.claudeCodeFinished(ok, before: before)
        }
    }

    func cancelClaudeCode() { claudeCache.cancel() }

    /// 「稍后在偏好设置中下载」.
    func deferClaudeCode() {
        claudeSetupDeferred = true
        if sheet?.id == Sheet.claudeSetup.id { sheet = nil }
    }

    private func claudeCodeFinished(_ ok: Bool, before: String?) {
        guard ok, let version = claudeCache.installedVersion else { return } // failed / cancelled: the UI shows the state
        if sheet?.id == Sheet.claudeSetup.id, !baseNeedsSetup { sheet = nil }
        if before == nil {
            showToast("Claude Code 已就绪（\(version)），所有账号共用")
        } else if before != version {
            showToast("Claude Code 已更新到 \(version)")
        } else {
            showToast("Claude Code 已是最新（\(version)）")
        }
    }

    // MARK: cch CLI

    func refreshCLI() { cliStatus = CLIInstaller.current.status }

    /// Links `cch` (/usr/local/bin if writable, else ~/.local/bin); errors become a toast.
    func installCLI() {
        let inst = CLIInstaller.current
        do {
            let at = try inst.install()
            refreshCLI()
            showToast("已安装 cch → \(at)")
        } catch {
            refreshCLI()
            showToast("\(error)")
        }
    }

    /// /usr/local/bin through the administrator prompt (when it is not writable for this user).
    func installCLIAsAdmin() {
        guard let bundled = CLIInstaller.current.bundled else { showToast("只有从 cchouse.app 运行时才能安装 cch"); return }
        do {
            try CLIInstaller.runPrivileged(link: bundled)
            refreshCLI()
            showToast("已安装 cch → \(CLIInstaller.systemLink)")
        } catch { refreshCLI(); showToast("\(error)") }
    }

    func uninstallCLI() {
        let left = CLIInstaller.current.uninstall()
        if left.contains(CLIInstaller.systemLink) {
            do { try CLIInstaller.runPrivileged(link: nil) } catch { refreshCLI(); showToast("\(error)"); return }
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
        if t != .overview, rt.vmState == .stopped, rt.lifecycleRefusal == nil { rt.start() }
        if t == .terminal, rt.vmState == .running { rt.terminal.ensureOpen(cwd: rt.terminal.cwd ?? Self.defaultTerminalCwd(rt.config)) }
        if t == .browser, let v = rt.vmView { DispatchQueue.main.async { v.window?.makeFirstResponder(v) } }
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
                if case .success = r { self?.showToast("\(rt.config.displayName) 已就绪") }
            }
        case .stopping:
            break
        }
    }

    func shutdown(_ rt: AccountRuntime) {
        guard lifecycleAllowed(rt) else { return }
        rt.stop { [weak self] in self?.showToast("\(rt.config.displayName) 已关机") }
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
                case .success: self.showToast("\(rt.config.displayName) 已重启")
                case .failure(let error): self.dialog = .error("重启失败：\(error)")
                }
            }
        }
        if rt.operation?.kind == .restart, rt.vmState == .stopping { rt.bootText = label }
    }

    /// `~/share` when the account shares folders (all of them are visible there), else the guest home.
    static func defaultTerminalCwd(_ c: AccountConfig) -> String? {
        c.sharedFolders.isEmpty ? nil : c.shareRoot
    }

    // MARK: accounts

    func added(_ config: AccountConfig) -> AccountRuntime {
        let rt = AccountRuntime(config: config, store: store, legacyClipboardDisabled: !global.clipboardSync)
        wire(rt)
        runtimes.append(rt)
        selectedID = rt.id
        normalizeDefault()
        return rt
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
            if toast { showToast("已将 \(rt.config.displayName) 设为默认账号（cch claude）") }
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
            if let cleanupError { self.dialog = .error(String(describing: cleanupError)) }
            else { self.showToast("已删除 \(name)") }
        }
    }

    var runtimeMenuTitle: String { baseNeedsSetup ? "更新运行环境" : "重置…" }

    func openRuntimeMenuAction(for account: AccountRuntime) {
        if baseNeedsSetup {
            sheet = .baseSetup
        } else if lifecycleAllowed(account) {
            dialog = .reset(account)
        }
    }

    func reset(_ rt: AccountRuntime) {
        guard lifecycleAllowed(rt), requireCurrentCloneBase() else { return }
        let id = rt.id
        let reportFailure: (Error) -> Void = { [weak self] error in
            guard let self, !self.presentBaseRepair(for: error) else { return }
            self.showAccountRecoveryError(id, message: "重置失败：\(error)")
        }
        rt.runStoppedOperation(.reset, onFailure: reportFailure) { [weak self, weak rt] owner in
            guard let self, let rt else { return }
            self.resetMediaTasks[id] = Task { [weak self, weak rt] in
                guard let self, let rt else { return }
                defer { self.resetMediaTasks[id] = nil }
                do { try await rt.resetDisks(owner: owner) }
                catch {
                    guard !self.isQuitting, rt.operation == owner else { return }
                    rt.finishOperation(owner)
                    reportFailure(error)
                    return
                }
                guard !self.isQuitting, rt.operation == owner else { return }
                self.tab = .overview
                rt.start(owner: owner) { [weak self, weak rt] result in
                    guard let rt, rt.operation == owner else { return }
                    rt.finishOperation(owner)
                    switch result {
                    case .success: self?.showToast("\(rt.config.displayName) 已重置")
                    case .failure(let error): self?.dialog = .error("已重置，启动失败：\(error)")
                    }
                }
            }
        }
    }

    // MARK: 升级环境（保留登录态）

    func upgradeAvailable(_ rt: AccountRuntime) -> Bool {
        baseAvailable && !baseOutdated && AccountStore.UpgradeTarget(base: baseInfo) != nil
            && rt.lifecycleRefusal == nil && BaseUpgradePolicy.isAvailable(account: rt.config, base: baseInfo)
    }

    func presentUpgradeConfirmation(_ rt: AccountRuntime) {
        if let refusal = rt.upgradeAdmissionRefusal { showToast(refusal); return }
        guard requireCurrentCloneBase() else { return }
        do {
            dialog = .upgrade(rt, try store.upgradeTarget(for: rt.id))
        } catch {
            dialog = .error("升级环境失败：\(error)")
        }
    }

    func upgrade(_ rt: AccountRuntime, confirmedTarget: AccountStore.UpgradeTarget) {
        if let refusal = rt.upgradeAdmissionRefusal { showToast(refusal); return }
        do {
            _ = try store.upgradeTarget(for: rt.id, matching: confirmedTarget)
        } catch {
            dialog = .error("升级环境失败：\(error)")
            return
        }
        guard let owner = rt.beginOperation(.upgrade) else { return }
        let migration = UpgradeMigration(store: store, host: rt, id: rt.id, confirmedTarget: confirmedTarget, owner: owner,
                                         stillOwnsAccount: { [weak self, weak rt] in self?.isQuitting == false && rt?.operation == owner }) { [weak rt] phase in
            rt?.upgrading = phase
        }
        upgrades[rt.id] = migration
        rt.upgrading = .backingUp
        rt.vmView?.setGuestMachine(nil)
        if selectedID == rt.id { tab = .overview }
        migration.run { [weak self, weak rt] r in
            guard let self, let rt, self.upgrades[rt.id] === migration else { return }
            self.upgrades[rt.id] = nil
            rt.upgrading = nil
            guard rt.operation == owner else { return }
            rt.finishOperation(owner)
            switch r {
            case .success:
                self.showToast(migration.hadLoginState ? "\(rt.config.displayName) 已升级环境，Claude Code 登录态已保留（内置浏览器需重新登录）"
                                                       : "\(rt.config.displayName) 已升级环境")
                rt.refreshClaudeStatus()
            case .failure(let error):
                if !self.presentBaseRepair(for: error) {
                    self.showAccountRecoveryError(rt.id, message: "升级环境失败：\(error)")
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

    private func requireCurrentCloneBase() -> Bool {
        do {
            try store.requireCloneBase()
            return true
        } catch {
            sheet = .baseSetup
            showToast("\(error)")
            return false
        }
    }

    @discardableResult
    func presentBaseRepair(for error: Error) -> Bool {
        guard !isQuitting, error is BaseInstaller.InstalledMediaFailure else { return false }
        baseSetup.reportInstalledMediaFailure()
        sheet = .baseSetup
        return true
    }

    // MARK: diagnostics

    func exportDiagnostics() {
        let states = runtimes.map { rt in
            DiagnosticsExporter.AccountState(config: rt.config, vmState: "\(rt.vmState)", netConnected: rt.netConnected,
                                             lastError: rt.lastError, claudeLoggedIn: rt.claude?.loggedIn, claudePlan: rt.claude?.plan,
                                             upgradeAvailable: BaseUpgradePolicy.isAvailable(account: rt.config, base: baseInfo))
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
        panel.prompt = "添加"
        panel.message = "添加到 \(rt.config.displayName)\n\(Self.folderChooserAccessMessage)"
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self, resp == .OK, let url = panel.url else { completion(nil); return }
            do {
                let snap = try FolderPolicy.inspect(url.path)
                if let w = FolderPolicy.warning(for: snap, dataRoot: self.store.paths.root.path), w.isBlocking {
                    self.showToast(w.message); completion(nil); return
                }
                completion(snap)
            } catch {
                self.showToast("\(error)"); completion(nil)
            }
        }
        PanelPresenter.present(panel, over: window, completion: handle)
    }

    /// Adds the chosen folder. Sensitive locations still go through the confirmation dialog.
    /// Returns false when nothing was added (yet).
    @discardableResult
    func confirmFolder(_ snap: FolderSnapshot, alias: String, to rt: AccountRuntime) -> Bool {
        guard lifecycleAllowed(rt) else { return false }
        if rt.config.sharedFolders.contains(where: { $0.hostPath == snap.realPath && $0.identity == snap.identity }) {
            showToast("已在列表中"); return false
        }
        if let w = FolderPolicy.warning(for: snap, dataRoot: store.paths.root.path) {
            dialog = w.isBlocking ? .error(w.message) : .folderWarning(rt, snapshot: snap, warning: w, alias: alias)
            return false
        }
        return addFolder(snap, to: rt, alias: alias)
    }

    @discardableResult
    func addFolder(_ snap: FolderSnapshot, to rt: AccountRuntime, sensitiveAck: Bool = false, alias: String? = nil) -> Bool {
        do {
            let f = try rt.addFolder(snap, sensitiveAck: sensitiveAck, alias: alias)
            showToast("已添加 \(FolderPolicy.guestDisplay(f.guestMount))")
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
        showToast("已移除 \(folder.shareName)", undo: { [weak self, weak rt] in
            guard let rt else { return }
            var restored = rt.config.sharedFolders
            restored.insert(folder, at: min(idx, restored.count))
            try? rt.setFolders(restored)
            self?.showToast("已撤销")
        })
    }

    // MARK: toast

    func showToast(_ message: String, undo: (() -> Void)? = nil, duration: TimeInterval? = nil) {
        toast = Toast(message: message, undo: undo)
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
        let pb = NSPasteboard.general
        sendHostClipboard(to: rt, context: context(for: rt), changeCount: pb.changeCount,
                          text: { pb.string(forType: .string) }, completion: completion)
    }

    func sendHostClipboard(to rt: AccountRuntime, context: ClipboardPolicy.Context, changeCount: Int,
                           text: () -> String?, completion: (() -> Void)?) {
        switch clipboard.hostPush(for: rt.id, context: context, guestConnected: rt.guest.isConnected,
                                  changeCount: changeCount, text: text) {
        case .none:
            completion?()
        case .tooLarge:
            showToast("剪贴板内容编码后超过 1 MiB，未同步到账号环境"); completion?()
        case .send(let req):
            let id = rt.id
            rt.guest.send(req, timeout: 2) { [weak self] result in
                if case .failure = result { self?.clipboard.hostPushFailed(for: id, changeCount: changeCount) }
                completion?()
            }
        }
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
        case .guiReady, .unknown:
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
                self.showToast("\(rt.config.displayName) 的登录等待已超时，可在终端重新运行 claude 登录")
                return
            }
            rt.guest.send(.claudeStatus) { r in
                guard case .success(let body) = r, ClaudeStatus(body: body).loggedIn, self.oauthPending == rt.id else { return }
                t.invalidate()
                rt.refreshClaudeStatus()
                self.oauthPending = nil
                self.setTab(.terminal, byUser: false)
                self.showToast("\(rt.config.displayName) 已登录")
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
        imeVisible.toggle()
    }

    func sendIME(_ text: String) {
        guard let rt = selected, rt.lifecycleRefusal == nil, !text.isEmpty else { return }
        imeVisible = false
        rt.guest.send(.pasteText(text)) { [weak self] r in
            guard let self, self.selected === rt, self.tab == .browser, rt.lifecycleRefusal == nil else { return }
            if case .failure(let e) = r { self.showToast("输入失败：\(e)") }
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
        resetMediaTasks.values.forEach { $0.cancel() }
        upgrades.values.forEach { $0.cancelMediaVerification() }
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
        // Issue #24: a 「取消」 right before quitting still gets its resume point onto disk (at most 1 s).
        guard let baseSetup else { return completeQuit() }
        baseSetup.whenCancelledTransfersSettle(timeout: 1) { [self] in completeQuit() }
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

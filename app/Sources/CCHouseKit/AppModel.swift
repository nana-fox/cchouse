import AppKit
import CCHCore
import Combine
import Foundation

/// App-wide state behind the single window, the menu bar extra and the control socket.
@MainActor
final class AppModel: ObservableObject {
    static weak var shared: AppModel?

    enum Tab: String, CaseIterable, Identifiable {
        case overview, browser, terminal, application
        static let standard: [Self] = [.overview, .browser, .terminal]
        var id: String { rawValue }
        var title: String {
            switch self {
            case .overview: "概览"
            case .browser: "浏览器"
            case .terminal: "终端"
            case .application: "应用"
            }
        }
        var keyEquivalent: String { String((Self.allCases.firstIndex(of: self) ?? 0) + 1) }
        var shortcutLabel: String { "⌘" + keyEquivalent }
    }

    struct Toast: Identifiable, Equatable {
        let id = UUID()
        var message: String
        var undo: (() -> Void)?
        static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
    }

    enum ActiveTerminalAction: String {
        case shutdown = "关机"
        case restart = "重启"
    }

    struct FlagExitIPPrompt: Equatable {
        let ip: String
        let reason: FlaggedExitReason
        let sourceEnvName: String?
        let affectedIDs: [AccountID]
        let affectedNames: [String]

        var title: String { "标记出口风险？" }
        var message: String {
            "检测到以下正在运行的环境也使用同一出口 IP（\(ip)）：\(affectedNames.joined(separator: "、"))。是否同时暂停它们的联网以防关联？"
        }
    }

    enum LowSpaceStart { case environment(announce: Bool), desktop }

    enum Dialog: Identifiable {
        case lowDiskSpaceStart(AccountRuntime, UInt64, LowSpaceStart)
        case activeTerminal(AccountRuntime, ActiveTerminalAction, vm: UUID)
        case reset(AccountRuntime)
        case delete(AccountRuntime)
        case repairPluginSettings(AccountRuntime, AccountStore.PluginSettingsRepair)
        case folderWarning(AccountRuntime, snapshot: FolderSnapshot, warning: OverviewSpec.FolderWarning, alias: String?)
        case error(String)
        case recoveryError(String)
        case desktopGrant(DesktopGrantPrompt)
        case desktopOpen(DesktopOpenPrompt)
        case flagExitIP(FlagExitIPPrompt)

        var id: String {
            switch self {
            case .activeTerminal(let r, let action, let vm): return "\(action)-\(r.id)-\(vm)"
            case .lowDiskSpaceStart(let r, _, _): return "low-space-\(r.id)"
            case .reset(let r): return "reset-\(r.id)"
            case .delete(let r): return "delete-\(r.id)"
            case .repairPluginSettings(let r, _): return "repair-plugin-settings-\(r.id)"
            case .folderWarning(let r, let p, _, _): return "warn-\(r.id)-\(p.realPath)"
            case .error(let m): return "error-\(m)"
            case .recoveryError: return "recovery-error"
            case .desktopGrant(let prompt): return prompt.id.uuidString
            case .desktopOpen: return "desktop-open"
            case .flagExitIP(let p): return "flag-exit-\(p.ip)-\(p.reason.rawValue)"
            }
        }
    }

    enum Sheet: Identifiable {
        case accountEntry(AccountEntryMode, prefill: String?)
        /// 更换 / 配置 / 升级 node (the wizard picks its flavor from the account's network mode).
        case replaceNode(AccountRuntime)
        case renameAccount(AccountRuntime)
        case exportBackup(AccountRuntime)
        case preferences
        /// 获取 / 更新系统底包 (download or import).
        case baseSetup
        case guide
        /// The global 扩展 sheet (docs/ux/README.md §11.2).
        case extensions
        case hostConnect(HostConnectConfirmationSpec, PluginLibrary.Entry, CCHPaths, confirm: () -> Void)

        var id: String {
            switch self {
            case .accountEntry: return "account-entry"
            case .replaceNode(let r): return "replace-\(r.id)"
            case .renameAccount(let r): return "rename-\(r.id)"
            case .exportBackup(let r): return "export-\(r.id)"
            case .preferences: return "prefs"
            case .baseSetup: return "base"
            case .guide: return "guide"
            case .extensions: return "extensions"
            case .hostConnect: return "host-connect"
            }
        }
    }

    @Published private(set) var runtimes: [AccountRuntime] = [] {
        didSet { hostRevocations.replace(runtimes.map(\.hostRevocation)) }
    }
    private let hostRevocations = HostRevocationRegistry()
    @Published var selectedID: AccountID? {
        willSet { if newValue != selectedID { selected?.vmView?.invalidateShortcutRouting() } }
        didSet { if oldValue != selectedID { selectionChanged() } }
    }
    @Published var serviceID: String?
    @Published var tab: Tab = .overview {
        didSet {
            if serviceID != nil { serviceID = nil }
            guard oldValue != tab else { return }
            navigationGeneration &+= 1
            desktopCoordinator.cancelFocusRequest()
        }
    }
    /// Bumped on every tab or account change: a reply that arrives later only navigates if nothing moved.
    private(set) var navigationGeneration: UInt64 = 0

    /// Loss of the main window interrupts a pending click even if it becomes key again before the reply.
    func workspaceResignedKey() {
        navigationGeneration &+= 1
        desktopCoordinator.clearLaunchNavigation()
    }

    /// Accounts whose host→guest clipboard is suspended after a programmatic focus; preserves
    /// suspension across VM restarts (see ClipboardOAuthCoordinator) and is observed by diagnostics/tests.
    /// Written by ClipboardOAuthCoordinator.
    @Published var clipboardPaused: Set<AccountID> = []
    @Published var imeVisible = false
    /// Preserved across the first-run preparation page and the 0-account welcome page.
    @Published var onboardingSlide: OnboardingSpec.Slide = .isolation
    /// Bumped when 从备份恢复账号… is asked for while the account-entry sheet is already open.
    @Published private(set) var accountEntryRestoreRequest = 0
    @Published var toast: Toast?
    @Published var dialog: Dialog? {
        didSet { navigationGeneration &+= 1 }
    }
    @Published var desktopActions: [ObjectIdentifier: DesktopAppAction] = [:]
    /// Written by DesktopAppCoordinator; read through `capacityWarning(for:)` and the desktop row.
    @Published var desktopCapacity: [ObjectIdentifier: DesktopSpaceFailure] = [:]
    @Published var desktopReinstallAccounts: Set<AccountID> = []
    /// The sheet may already be locked (e.g. creating a new account) before a runtime exists.
    var sheetDismissDisabled = false
    @Published var sheet: Sheet? {
        didSet {
            if sheet?.id != oldValue?.id { sheetDismissDisabled = false }
            navigationGeneration &+= 1
            if oldValue == nil, sheet != nil {
                pendingAfterSheetDismiss = nil
            }
            if case .extensions? = sheet, oldValue?.id != Sheet.extensions.id {
                extensionsCatalog.beginSheetSession(target: selected)
            }
            if case .extensions? = oldValue, sheet?.id != Sheet.extensions.id {
                extensionsCatalog.endSheetSession()
            }
            // Changing the node may restart the VM: not while another operation owns it.
            if case .replaceNode(let rt)? = sheet, !lifecycleAllowed(rt) { sheet = nil }
            if case .renameAccount(let rt)? = sheet, rt.powerControl.renameRefusal != nil { sheet = nil }
        }
    }
    /// Action queued to run after the currently presented sheet finishes dismissing
    /// (so macOS SwiftUI does not swallow a follow-up `.alert`).
    private(set) var pendingAfterSheetDismiss: (() -> Void)?

    func scheduleAfterSheetDismiss(_ action: @escaping () -> Void) {
        pendingAfterSheetDismiss = action
    }

    func runPendingAfterSheetDismiss() {
        let action = pendingAfterSheetDismiss
        pendingAfterSheetDismiss = nil
        action?()
    }
    /// A global command must never replace an open sheet or interrupt a dialog.
    var canPresentGlobalSheet: Bool { sheet == nil && dialog == nil }
    var canOpenExtensions: Bool { canPresentGlobalSheet }

    @discardableResult
    func presentGlobalSheet(_ destination: Sheet) -> Bool {
        guard canPresentGlobalSheet else { return false }
        sheet = destination
        return true
    }
    @Published var global: GlobalState
    @Published private(set) var baseInfo: BaseManifest?
    var baseAvailable: Bool { baseInfo != nil }
    var baseVersion: String? { baseInfo?.version }
    var baseUpdateAvailable: Bool {
        RuntimeFreshness.updateAvailable(installedDiskID: baseInfo?.diskID, bundledDiskID: baseSetup.manifest?.diskID)
    }
    private(set) var baseSetup: BaseSetup!
    /// 诊断包 / 磁盘占用 / 官方发布页.
    let maintenance: MaintenanceCenter
    /// In-app updater (Sparkle 2 in production builds; test double or disabled fallback elsewhere).
    private(set) var updater: any AppUpdating
    enum BackupTransferActivity: Equatable {
        case uploading
        case downloading

        var description: String {
            switch self {
            case .uploading: return "上传备份链接"
            case .downloading: return "下载备份链接"
            }
        }
    }
    @Published private(set) var activeBackupTransfers: [UUID: BackupTransferActivity] = [:]
    @Published private var backupReads = 0
    private var didCheckRuntimeAtFirstWindow = false
    /// Claude Code downloaded once on the Mac (host network) and shared by every account.
    let claudeCache: ClaudeCache
    private let netWatcherDebounce: TimeInterval
    private let hostCurrentPathProvider: (@Sendable () -> NetworkChangeFilter.Signature)?
    private lazy var netWatcher = HostNetworkWatcher(
        debounce: netWatcherDebounce,
        currentPath: hostCurrentPathProvider,
        pathChanged: { [hostRevocations] change in
            hostRevocations.hostPathChanged(change)
        },
        pathActions: .init(
            invalidateWithReason: { [weak self] path, reason in
                self?.runtimes.forEach { $0.hostNetworkInvalidated(path, reason: reason) }
            },
            restored: { [weak self] path in
                self?.runtimes.forEach { $0.hostNetworkRestored(path) }
                self?.baseSetup?.notifyNetworkRestored()
            },
            recoverAtEpoch: { [weak self] _, epoch in
                self?.runtimes.forEach { $0.hostNetworkRecovered(hostEpoch: epoch) }
                self?.baseSetup?.notifyNetworkRestored()
            }
        )
    )
    private var recoveryAccountIDs: Set<AccountID> = []
    /// 偏好设置 → cch 命令行工具.
    @Published private(set) var cliStatus: CLIInstaller.Status = CLIInstaller.current.status
    @Published private(set) var cliError: String?
    @Published private(set) var cliBusy = false
    private(set) var cliTask: Task<Void, Never>?
    var cliInstallerProvider: () -> CLIInstaller = { CLIInstaller.current }
    var cliPrivilegedRunner: @Sendable (String?) async throws -> Void = { try await CLIInstaller.runPrivileged(link: $0) }

    let store: AccountStore
    let flaggedExits: FlaggedExitStore
    /// Written by NetworkPolicyCoordinator.
    @Published var flaggedExitRecords: [String: FlaggedExitRecord] = [:]
    let relayPresets: RelayPresetStore
    @Published private(set) var relayPresetSummaries: [RelayPresetSummary] = []
    lazy var plugins = PluginManager(model: self)
    /// The 扩展 sheet's index, installs and removals; outlives the sheet so work continues in the background.
    lazy var extensionsCatalog = ExtensionsCatalog(model: self)
    /// Window and menu services of the App host: AppDelegate wires them at launch; inert otherwise (tests).
    var hostHooks = AppHostHooks()
    private(set) lazy var desktopCoordinator = DesktopAppCoordinator(model: self)
    private(set) lazy var pluginCoordinator = PluginCoordinator(model: self)
    private(set) lazy var clipboardOAuthCoordinator = ClipboardOAuthCoordinator(model: self)
    private(set) lazy var networkPolicyCoordinator = NetworkPolicyCoordinator(model: self)
    /// Exclusive per-data-root lock, held for the life of the process (released by the kernel on exit).
    private let instanceLock: InstanceLock
    private var control: ControlServer?
    @Published private(set) var isQuitting = false
    private var quitWaiters: [() -> Void] = []
    private var quitFinished = false
    private var bag: [AccountID: Set<AnyCancellable>] = [:]
    private(set) var gatewayRestartRequired: Set<AccountID> = []
    private var desktopCatalogSink: AnyCancellable?
    private var lastWorkspaceTabs = Tab.standard
    private var spaceTimer: Timer?
    private var hostSpace = HostDiskSpaceGuard()
    @Published private var hostFreeBytes: UInt64?
    @Published private(set) var hostDiskSpaceWarning: String?

    @discardableResult
    func refreshHostDiskSpace() -> HostDiskSpaceGuard.Level {
        let available = store.availableBytes(store.paths.accountsDir)
        if hostFreeBytes != available { hostFreeBytes = available }
        guard let bytes = available else { return hostSpace.level }
        let level = hostSpace.update(availableBytes: bytes)
        let message = level == .normal ? nil : "Mac 可用空间仅剩 \(HostDiskSpaceGuard.formatGiB(bytes))，文件可能无法保存。请释放空间。"
        if message != hostDiskSpaceWarning {
            hostDiskSpaceWarning = message
            if message == nil { baseSetup.notifyResourceAvailabilityChanged() }
        }
        return level
    }

    /// An install can require more space than the general warning thresholds.
    func spaceNote(for rt: AccountRuntime) -> String? {
        let reading = rt.guestSpace.flatMap { rt.acceptsReadyVM($0.vm) ? $0 : nil }
        var issue: OverviewSpec.GuestSpaceIssue?
        if reading?.low == true {
            issue = .space
        } else if reading?.freeBytes == nil, reading != nil || rt.guestStartupError != nil {
            issue = .unreadable
        }
        var macFree = hostFreeBytes
        var macLow = macFree != nil && hostDiskSpaceWarning != nil
        switch capacityWarning(for: rt) {
        case .accountSpace(_, _, let shortfall)?:
            issue = shortfall == .bytes ? .space : .files
        case .macSpace(_, let target)?:
            // Match recheckCapacity when the cache and the account disk are on different volumes.
            macFree = store.availableBytes(target == .cache ? rt.paths.root : rt.paths.disk(rt.id))
            macLow = true
        case .checkFailed?, nil: break
        }
        // An upgrade that exited with 73 leaves the VM off and allows one ordinary boot for cleanup.
        if rt.vmState == .stopped, case .skipNextOrdinaryBoot(_, false) = rt.upgradeRetryLock {
            issue = .afterUpgradeFailure
        }
        return OverviewSpec.spaceNote(guestFree: reading?.freeBytes, issue: issue, macFree: macFree, macLow: macLow)
    }

    private var toastTimer: Timer?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var timeZoneObserver: NSObjectProtocol?
    /// Fires whenever any runtime changes (menu bar extra, sidebar dots).
    let anyChange = PassthroughSubject<Void, Never>()

    /// Throws `DataLayout.Refusal` when the data root is not ours (AppDelegate alerts and quits);
    /// a refusal that turns up later, on any write, is shown every time via `layoutRefused`.
    convenience init(paths: CCHPaths = .resolve()) throws {
        try self.init(paths: paths, secrets: nil)
    }

    convenience init(paths: CCHPaths = .resolve(), updater: any AppUpdating) throws {
        try self.init(paths: paths, secrets: nil, updater: updater)
    }

    init(paths: CCHPaths, secrets: SecretStore?, runtimeBundle: Bundle = .main,
         hostActivation: PluginHostActivation? = nil, makeClaudeCache: ((CCHPaths) -> ClaudeCache)? = nil,
         baseSetupInputs: BaseSetup.Inputs? = nil, updater: (any AppUpdating)? = nil,
         netWatcherDebounce: TimeInterval = 2,
         hostCurrentPathProvider: (@Sendable () -> NetworkChangeFilter.Signature)? = nil,
         legacySidebarDefaults: UserDefaults? = nil) throws {
        self.netWatcherDebounce = netWatcherDebounce
        self.hostCurrentPathProvider = hostCurrentPathProvider
        store = AccountStore(paths: paths, secrets: secrets, hostActivation: hostActivation)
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
        flaggedExits = FlaggedExitStore(paths: paths)
        flaggedExitRecords = Dictionary(uniqueKeysWithValues: flaggedExits.allRecords().map { ($0.ip, $0) })
        relayPresets = RelayPresetStore(paths: paths, kind: store.secrets.kind)
        relayPresetSummaries = relayPresets.listSummaries()
        maintenance = MaintenanceCenter(paths: paths)
        self.updater = updater ?? DisabledAppUpdater()
        claudeCache = makeClaudeCache?(paths) ?? ClaudeCache(paths: paths)
        baseInfo = store.baseInfo
        let loaded = store.loadAllReporting()
        // Recover first. No control socket or runtime may start an account during this pass.
        for config in loaded.configs {
            _ = store.prepareDesktopRegistration(config.id)
        }
        runtimes = loaded.configs.map { AccountRuntime(config: $0, store: store) }
        runtimes.forEach(wire)
        if let defaults = legacySidebarDefaults ?? Self.legacySidebarDefaults(for: paths) { importSidebarItems(from: defaults) }
        reconcileRecoveredSidebarItems()
        selectedID = global.selectedAccount.flatMap { id in runtimes.first { $0.id == id }?.id } ?? runtimes.first?.id
        AppModel.shared = self
        let resolvedInputs = baseSetupInputs ?? (try? BaseSetup.Inputs.bundled(
            in: store.paths, bundle: runtimeBundle,
            beforeVMStart: { [weak self] in
                let shouldYield = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return true }
                    // First-time setup (no base yet) runs without idle restriction; once a usable base
                    // exists, both background and foreground provisioning must yield if accounts are busy.
                    return self.baseAvailable && !self.canProvisionBaseInBackground
                }
                if shouldYield { throw BaseSetup.ResourceBusyYield() }
            }
        ))
        baseSetup = BaseSetup(
            store: store, claudeCache: claudeCache, inputs: resolvedInputs,
            canProvisionNow: { [weak self] in self?.canProvisionBaseInBackground == true },
            idleGraceDelay: baseSetupInputs == nil ? BaseSetup.defaultIdleGraceDelay : .zero,
            onBackgroundFinished: { [weak self] ok in self?.setupFinished(ok, background: true) },
            onFinished: { [weak self] ok in self?.setupFinished(ok, background: false) }
        )
        // 「+ 新建账号」 and the menu follow the download / install state (canCreateAccount).
        baseSetupSink = baseSetup.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        normalizeDefault()
        store.onLayoutRefusal = { [weak self] r in
            if Thread.isMainThread { MainActor.assumeIsolated { self?.layoutRefused(r) } }
            else { DispatchQueue.main.async { self?.layoutRefused(r) } }
        }
        let startup = Self.summarizeStartupRecovery(
            recovery: recovery,
            loaded: loaded,
            hadCorruptedState: store.consumeStateCorruptionBackup() != nil
        )
        recoveryAccountIDs = startup.recoveryAccountIDs
        if !startup.blocking.isEmpty {
            let message = startup.blocking.joined(separator: "\n\n")
            dialog = startup.isRecoveryError ? .recoveryError(message) : .error(message)
        }
        if !startup.informational.isEmpty {
            let toast = startup.informational.joined(separator: "；")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self else { return }
                let duration: TimeInterval = 6
                self.showToast(toast, duration: duration)
            }
        }
        NSLog("cchouse: data \(paths.root.path); node secrets: \(store.secrets.kind.label)")
        #if DEBUG
        if !previewRoot { startRuntimeServices(paths: paths) }
        #else
        startRuntimeServices(paths: paths)
        #endif
        maintenanceSink = maintenance.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        updaterSink = self.updater.stateDidChange.sink { [weak self] in
            self?.objectWillChange.send()
            self?.anyChange.send()
        }
        claudeSink = claudeCache.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        desktopCatalogSink = store.desktopCatalog.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        claudeCache.refresh()
        #if DEBUG
        applyUIPreviewStateIfRequested()
        #endif
    }

    deinit {
        spaceTimer?.invalidate()
        toastTimer?.invalidate()
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let timeZoneObserver {
            NotificationCenter.default.removeObserver(timeZoneObserver)
        }
    }

    private static func cleanOrphanRunLogs(in runDir: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: runDir.path) else { return }
        for name in names where name.hasSuffix("-xray.log") {
            unlink(runDir.appendingPathComponent(name).path) // Never a directory.
        }
    }

    struct StartupRecoveryEntry: Equatable {
        enum Kind: Equatable {
            case blocking
            case informational
        }

        let kind: Kind
        let message: String
    }

    struct StartupRecoverySummary: Equatable {
        var blocking: [String] = []
        var informational: [String] = []
        var isRecoveryError: Bool = false
        var recoveryAccountIDs: Set<AccountID> = []
    }

    static func partitionStartupRecoveryEntries(_ entries: [StartupRecoveryEntry]) -> (blocking: [String], informational: [String]) {
        var blocking: [String] = []
        var informational: [String] = []
        for entry in entries {
            switch entry.kind {
            case .blocking: blocking.append(entry.message)
            case .informational: informational.append(entry.message)
            }
        }
        return (blocking, informational)
    }

    static func summarizeStartupRecovery(
        recovery: AccountStore.Recovery,
        loaded: AccountStore.LoadedAccounts,
        hadCorruptedState: Bool
    ) -> StartupRecoverySummary {
        var entries: [StartupRecoveryEntry] = []
        if !recovery.bindingRecovered.isEmpty {
            entries.append(.init(
                kind: .informational,
                message: "已处理上次中断的网络绑定："
                    + recovery.bindingRecovered.map(\.rawValue).joined(separator: "、")
            ))
        }
        if !recovery.bindingFailed.isEmpty {
            entries.append(.init(
                kind: .blocking,
                message: "以下环境的网络绑定恢复失败，暂不加载：\n"
                    + recovery.bindingFailed.map { "\($0.0)：\(AccountErrorPresentation.message($0.1))" }.joined(separator: "、")
            ))
        }
        if !recovery.resetRecovered.isEmpty {
            entries.append(.init(
                kind: .informational,
                message: "上次中断的重置已恢复："
                    + recovery.resetRecovered.map(\.rawValue).joined(separator: "、")
            ))
        }
        if !recovery.resetFailed.isEmpty {
            entries.append(.init(
                kind: .blocking,
                message: "以下环境的重置恢复失败，暂不加载：\n"
                    + recovery.resetFailed.map { "\($0.0)：\(AccountErrorPresentation.message($0.1))" }.joined(separator: "、")
            ))
        }
        if !recovery.failed.isEmpty {
            entries.append(.init(
                kind: .blocking,
                message: "以下环境有未完成的操作需要处理，暂不加载：\n"
                    + recovery.failed.map { "\($0.0)：\(AccountErrorPresentation.message($0.1))" }.joined(separator: "\n")
            ))
        }
        var (blocking, informational) = partitionStartupRecoveryEntries(entries)
        if hadCorruptedState {
            informational.append("检测到状态文件损坏，已保留备份并恢复默认状态")
        }
        if !loaded.failures.isEmpty {
            blocking.append("以下环境未加载：\n" + loaded.failures.map { "\($0.0)：\(AccountErrorPresentation.message($0.1))" }.joined(separator: "\n"))
        }
        if !recovery.cleanupFailures.isEmpty {
            blocking.append("环境清理未完成，重启 cchouse 将重试：\n" + recovery.cleanupFailures.map { "\($0)" }.joined(separator: "\n"))
        }
        if let error = loaded.enumerationError {
            blocking.append(UserErrorFormatter.prefixed("环境列表无法读取", error))
        }
        let recoveryAccountIDs = Set((recovery.failed + recovery.bindingFailed + recovery.resetFailed + loaded.failures).map(\.0))
        let isRecoveryError = !recovery.failed.isEmpty || !recovery.bindingFailed.isEmpty || !recovery.resetFailed.isEmpty
            || !loaded.failures.isEmpty || !recovery.cleanupFailures.isEmpty
        return StartupRecoverySummary(
            blocking: blocking,
            informational: informational,
            isRecoveryError: isRecoveryError,
            recoveryAccountIDs: recoveryAccountIDs
        )
    }

    private static func performStartupRecovery(paths: CCHPaths, store: AccountStore) -> AccountStore.Recovery {
        // Before any account starts: kill Xray children orphaned by a crashed previous instance.
        XraySupervisor.reapOrphans(runDir: paths.runDir)
        cleanOrphanRunLogs(in: paths.runDir)
        BaseSetup.cleanStaging(in: paths)
        store.cleanBackupStaging()
        ClaudeCacheStorage.cleanOrphanInstalls(in: paths)
        var recovery = store.recoverInterruptedTransactions()
        PluginManager.recoverAtLaunch(store: store, failures: &recovery.cleanupFailures)
        return recovery
    }

    private func startRuntimeServices(paths: CCHPaths) {
        refreshHostDiskSpace()
        spaceTimer = mainTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.refreshHostDiskSpace()
        }
        plugins.startRemovalRecovery()
        let server = ControlServer(path: paths.controlSocket, model: self)
        do { try server.start(); control = server } catch { NSLog("cchouse: control.sock: \(error)") }
        clipboardOAuthCoordinator.startClipboardTimer()
        // Gate fixed-node gateways before system sleep, then verify exit IPs and sync guest clocks on wake.
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification,
                                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSystemWillSleep() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                         object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSystemWake() }
        }
        timeZoneObserver = NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange,
                                                                  object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSystemTimeZoneDidChange() }
        }
        netWatcher.start()
    }

    static let sleepGatewayDrainLimit: TimeInterval = 1

    #if DEBUG
    var sleepGatewayDrainTimeoutForTesting: TimeInterval?
    func observeHostPathForTesting(_ sig: NetworkChangeFilter.Signature) { netWatcher.observe(sig) }
    func handleHostPathUpdateForTesting(_ sig: NetworkChangeFilter.Signature) { netWatcher.handlePathUpdate(sig) }
    #endif

    func handleSystemWillSleep() {
        guard !isQuitting else { return }
        netWatcher.hostWillSleep()
        let group = DispatchGroup()
        var needsDrain = false
        for rt in runtimes where rt.hasLiveFixedNetwork {
            needsDrain = true
            group.enter()
            rt.hostRevocation.gatewayQueue.async {
                group.leave()
            }
        }
        if needsDrain {
            let limit: TimeInterval
            #if DEBUG
            limit = sleepGatewayDrainTimeoutForTesting ?? Self.sleepGatewayDrainLimit
            #else
            limit = Self.sleepGatewayDrainLimit
            #endif
            if group.wait(timeout: .now() + limit) == .timedOut {
                NSLog("cchouse: sleep gateway pause barrier timed out after %.2fs", limit)
            }
        }
    }

    func handleSystemWake() {
        guard !isQuitting else { return }
        refreshHostDiskSpace()
        netWatcher.hostDidWake()
        runtimes.forEach { $0.handleHostWake() }
    }

    func handleSystemTimeZoneDidChange() {
        runtimes.forEach { $0.handleHostTimeZoneChanged() }
    }

    #if DEBUG
    static let uiPreviewMarkerName = ".cch-ui-preview-fixture"
    static let uiPreviewMarkerContent = "cch-ui-preview-fixture"

    private(set) var isUIPreviewMode = false
    @Published var desktopPreview: DesktopUXPreview?
    var extensionSheetPreview: (services: ExtensionsSheetSpec, applications: ExtensionsSheetSpec)?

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
        store.desktopCatalog.autoRefreshEnabled = false
        let artifacts = PluginArtifactStore(paths: store.paths)
        if let lease = try? artifacts.tryLibraryLock() {
            defer { withExtendedLifetime(lease) {} }
            store.pluginLibrary = try? artifacts.readLibrary(in: lease.directory)
        }
        if env["CCH_PREVIEW_SHOWCASE"] == "1" {
            if let work = runtimes.first(where: { $0.id.rawValue == "work" }) {
                let status = ClaudeStatus(
                    loggedIn: true,
                    email: "alice@example.com",
                    plan: "Max",
                    usageCache: [
                        ClaudeStatus.Window(period: .fiveHour, percent: 28, reset: Date().addingTimeInterval(3600), now: Date()),
                        ClaudeStatus.Window(period: .sevenDay, percent: 44, reset: Date().addingTimeInterval(4 * 86400), now: Date()),
                    ].compactMap { $0 },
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
                    usageCache: [
                        ClaudeStatus.Window(period: .fiveHour, percent: 28, reset: Date().addingTimeInterval(3600), now: Date()),
                        ClaudeStatus.Window(period: .sevenDay, percent: 44, reset: Date().addingTimeInterval(4 * 86400), now: Date()),
                    ].compactMap { $0 },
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
        if let variant = env["CCH_PREVIEW_DESKTOP"], ["cached", "installed", "window"].contains(variant),
           let id = AccountID("cc01"), let rt = runtime(id) {
            desktopPreview = DesktopUXPreview(account: rt.id, installed: variant != "cached", window: variant == "window")
            var library = PluginLibrary()
            if let service = try? DesktopUXPreview.service() {
                library.plugins = [service]
                if variant != "cached" {
                    var settings = AccountPluginSettings()
                    settings.plugins[service.id] = .init(enabled: false)
                    try? settings.write(rt.id, in: store.paths)
                    rt.plugins.refreshListeners()
                }
            }
            store.pluginLibrary = library
            extensionSheetPreview = DesktopUXPreview.sheet(applicationFailure: variant == "cached",
                                                           accountName: selected?.config.displayName)
        }
        if let tabRaw = env["CCH_PREVIEW_TAB"], let targetTab = Tab(rawValue: tabRaw) {
            tab = targetTab
        }
        if let sheetKind = env["CCH_PREVIEW_SHEET"] {
            switch sheetKind {
            case "folderWarning":
                if let rt = selected, let warning = OverviewSpec.FolderWarning(sensitive: nil, connected: true) {
                    let snap = FolderSnapshot(realPath: "", identity: .init(dev: 0, ino: 0))
                    dialog = .folderWarning(rt, snapshot: snap, warning: warning, alias: nil)
                }
            case "newAccount":
                sheet = .accountEntry(.new, prefill: nil)
            case "preferences":
                sheet = .preferences
            case "guide":
                sheet = .guide
            case "extensions":
                sheet = .extensions
            default:
                break
            }
        }
    }
    #endif
    private var maintenanceSink: AnyCancellable?
    private var updaterSink: AnyCancellable?
    private var claudeSink: AnyCancellable?
    private var baseSetupSink: AnyCancellable?

    func attachUpdater(_ updater: any AppUpdating) {
        self.updater = updater
        updaterSink = updater.stateDidChange.sink { [weak self] in
            self?.objectWillChange.send()
            self?.anyChange.send()
        }
        objectWillChange.send()
        anyChange.send()
    }

    @discardableResult
    func beginBackupTransfer(_ activity: BackupTransferActivity) -> UUID {
        let token = UUID()
        activeBackupTransfers[token] = activity
        anyChange.send()
        return token
    }

    func endBackupTransfer(_ token: UUID) {
        guard activeBackupTransfers.removeValue(forKey: token) != nil else { return }
        anyChange.send()
    }

    /// Held from before a check or restore starts until its task has ended, also after its sheet was closed.
    func beginBackupRead() { backupReads += 1 }
    func endBackupRead() { backupReads -= 1 }
    var backupCopiesInUse: Bool { backupReads > 0 || !activeBackupTransfers.isEmpty }

    static let backupCopiesBusy = "正在下载或恢复备份，完成后才能删除。"

    func deleteLinkCopy(_ copy: BackupLinkDownloadStore.LocalCopy) throws {
        guard !backupCopiesInUse else { throw RuntimeError(Self.backupCopiesBusy) }
        defer { refreshDiskUsage() }
        try store.deleteBackupLinkCopy(copy)
    }

    func updateActivitySnapshot(forMenuQuit: Bool = false) -> AppUpdateActivitySnapshot {
        // After a stop timeout the permit protects the disk until restart. Only a user quit
        // may ignore it. Still check the other accounts, and keep updater relaunch conservative.
        let accountOp = runtimes.first { $0.operation != nil && (!forMenuQuit || !$0.stopWedged) }?
            .operation?.kind.relaunchActivityDescription
        let upgrading = runtimes.contains { $0.isUpgrading }
        let backupTransfer = activeBackupTransfers.values.first?.description
        let desktopActivity = desktopCoordinator.activityDescription
        let pluginActivity = pluginCoordinator.activityDescription
        let runningCount = runtimes.filter { $0.vmState != .stopped }.count
        return AppUpdateActivitySnapshot(
            accountOperation: accountOp,
            accountUpgrading: upgrading,
            // stopAll cancels downloads and drains background work. Protect foreground installation.
            baseSetupWorking: forMenuQuit ? baseSetup.isWorking && !baseSetup.downloading : baseSetup.hasActiveWork,
            claudeCacheWorking: !forMenuQuit && claudeCache.isWorking,
            backupTransferActivity: backupTransfer,
            desktopAppActivity: desktopActivity,
            pluginActivity: pluginActivity,
            runningAccountCount: runningCount
        )
    }

    func observeUpdateActivityChanges(_ handler: @escaping () -> Void) -> AnyCancellable {
        let publishers: [AnyPublisher<Void, Never>] = [
            objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            anyChange.eraseToAnyPublisher(),
            baseSetup.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            claudeCache.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            extensionsCatalog.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            extensionsCatalog.applications.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
        ]
        return Publishers.MergeMany(publishers)
            .receive(on: DispatchQueue.main)
            .sink { handler() }
    }

    func checkForAppUpdates() {
        if updater.pendingReminderVersion != nil {
            updater.openPendingReminder()
        } else {
            updater.checkForUpdates()
        }
    }

    /// Every refused write surfaces as an explicit error; nothing is written (AccountStore.ensureLayout).
    private(set) var layoutRefusals = 0
    func layoutRefused(_ r: DataLayout.Refusal) {
        layoutRefusals += 1
        dialog = .error("cchouse 无法使用这个数据目录，本次操作未保存：\(r)")
    }

    /// Removes run/control.sock on quit so the CLI sees "not running" immediately.
    func shutdownControl() { spaceTimer?.invalidate(); control?.stop(); control = nil }

    var selected: AccountRuntime? { runtimes.first { $0.id == selectedID } }
    func runtime(_ id: AccountID) -> AccountRuntime? { runtimes.first { $0.id == id } }

    // MARK: exit IP risk (NetworkPolicyCoordinator)

    func flaggedExitRecord(for ip: String?) -> FlaggedExitRecord? { networkPolicyCoordinator.flaggedExitRecord(for: ip) }

    /// Other running online `fixed_node` environments sharing the exact same exit IP.
    func otherOnlineFixedRuntimesSharingExitIP(_ ip: String, excluding sourceID: AccountID) -> [AccountRuntime] {
        networkPolicyCoordinator.otherOnlineFixedRuntimesSharingExitIP(ip, excluding: sourceID)
    }

    /// Flags `ip` as risky, first asking whether to pause other online environments on the same exit IP.
    func requestFlagExitIP(_ ip: String, reason: FlaggedExitReason, from source: AccountRuntime, note: String? = nil) {
        networkPolicyCoordinator.requestFlagExitIP(ip, reason: reason, from: source, note: note)
    }

    @discardableResult
    func commitFlagExitIP(_ prompt: FlagExitIPPrompt, pauseAffected: Bool) -> Int {
        networkPolicyCoordinator.commitFlagExitIP(prompt, pauseAffected: pauseAffected)
    }

    @discardableResult
    func commitFlagExitIP(
        ip: String,
        reason: FlaggedExitReason,
        note: String? = nil,
        sourceEnvName: String? = nil,
        affectedIDs: [AccountID] = [],
        pauseAffected: Bool,
        at date: Date = Date()
    ) -> Int {
        networkPolicyCoordinator.commitFlagExitIP(ip: ip, reason: reason, note: note, sourceEnvName: sourceEnvName,
                                                  affectedIDs: affectedIDs, pauseAffected: pauseAffected, at: date)
    }

    func unflagExitIP(_ ip: String) { networkPolicyCoordinator.unflagExitIP(ip) }

    @discardableResult
    func saveRelayPreset(name: String, uri: String, at date: Date = Date()) throws -> RelayPresetSummary {
        if relayPresets.kind == .file {
            try store.ensureLayout()
        }
        let summary = try relayPresets.save(name: name, uri: uri, at: date)
        relayPresetSummaries = relayPresets.listSummaries()
        return summary
    }

    @discardableResult
    func renameRelayPreset(_ id: UUID, to name: String) throws -> RelayPresetSummary {
        if relayPresets.kind == .file {
            try store.ensureLayout()
        }
        let summary = try relayPresets.rename(id: id, to: name)
        relayPresetSummaries = relayPresets.listSummaries()
        return summary
    }

    @discardableResult
    func deleteRelayPreset(_ id: UUID) throws -> Bool {
        if relayPresets.kind == .file {
            try store.ensureLayout()
        }
        let removed = try relayPresets.delete(id: id)
        relayPresetSummaries = relayPresets.listSummaries()
        return removed
    }

    func relayPresetURI(for id: UUID) throws -> String? {
        try relayPresets.uri(for: id)
    }

    private func wire(_ rt: AccountRuntime) {
        rt.setColorScheme(guestColorScheme)
        rt.upgradeManifest = { [weak self] in
            guard let self, let manifest = self.baseSetup?.manifest,
                  AccountUpgrade.supports(manifest) else { return nil }
            return manifest
        }
        rt.browserManifest = { [weak self] in self?.baseSetup?.manifest }
        rt.browserPackagesReady = { [weak self] upgrade in
            if await ComponentDownloader.browserPackagesCached(upgrade) { return true }
            self?.baseSetup?.cacheBrowserPackages(upgrade)
            return false
        }
        rt.prepareUpgradePackages = { [weak self] upgrade in
            guard let setup = self?.baseSetup else { throw CancellationError() }
            return try await setup.prepareUpgradePackages(upgrade)
        }
        rt.preparationBlocksStart = { [weak self] in self?.baseBlocksAccountActions == true }
        rt.needsYieldBeforeStartVM = { [weak self] in self?.baseSetup?.needsYieldForAccountStart == true }
        rt.yieldBeforeStartVM = { [weak self] in await self?.baseSetup?.yieldForAccountStart() ?? true }
        rt.onGuestEvent = { [weak self] rt, e in self?.clipboardOAuthCoordinator.guestEvent(rt, e) }
        rt.terminal.onCopy = { [weak self, weak rt] text in
            guard let self, let rt else { return }
            self.clipboardOAuthCoordinator.terminalCopied(text, from: rt)
        }
        rt.onBindingRetryConfigChanged = { [weak self] in
            self?.showToast("环境设置已变化，请重新绑定网络，或将此环境关机后再启动。", duration: 6)
        }
        desktopCoordinator.wire(rt)
        let updates = rt.objectWillChange.sink { [weak self, weak rt] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.selected === rt { self.reconcileWorkspaceTabs() }
                self.anyChange.send()
                self.baseSetup?.notifyResourceAvailabilityChanged()
            }
        }
        // The runtime reports this terminal gateway failure once per VM. A later folder or clipboard
        // error can replace lastError, but only ending the VM clears its gateway failure.
        let gateway = rt.$gatewayFlushFailed.dropFirst().sink { [weak self, weak rt] failed in
            guard failed, let rt, rt.vmState == .starting || rt.vmState == .running else { return }
            self?.gatewayRestartRequired.insert(rt.id)
        }
        let power = rt.$vmState.removeDuplicates().sink { [weak self, weak rt] state in
            if state == .stopped, let rt {
                self?.gatewayRestartRequired.remove(rt.id)
                if self?.desktopActions[ObjectIdentifier(rt)]?.awaitingRestart != true {
                    self?.desktopActions[ObjectIdentifier(rt)] = nil
                }
                DispatchQueue.main.async { self?.baseSetup?.notifyResourceAvailabilityChanged() }
            }
        }
        bag[rt.id] = [updates, gateway, power]
    }

    private func selectionChanged() {
        serviceID = nil
        navigationGeneration &+= 1
        desktopCoordinator.cancelFocusRequest()
        desktopCoordinator.clearLaunchNavigation()
        imeVisible = false
        if tab != .overview, selected?.lifecycleRefusal != nil { tab = .overview }
        reconcileWorkspaceTabs()
        if let rt = selected { desktopCoordinator.focusDesktopWorkspace(visibleTab, in: rt) }
        global.selectedAccount = selectedID
        #if DEBUG
        if !isUIPreviewMode { store.saveState(global) }
        #else
        store.saveState(global)
        #endif
        anyChange.send()
    }

    var baseNeedsSetup: Bool { !baseAvailable }

    /// Foreground setup blocks account actions only when no usable base template exists yet.
    var baseBlocksAccountActions: Bool { !baseAvailable && baseSetup.isWorking }

    /// Offline provisioning runs a 4 GB VM; wait until no account VM or account transaction is active.
    var canProvisionBaseInBackground: Bool {
        !isQuitting && hostDiskSpaceWarning == nil
            && runtimes.allSatisfy { $0.vmState == .stopped && $0.operation == nil && $0.pluginBeingEdited == nil }
    }

    var localChromiumMajor: Int? {
        baseSetup.manifest?.debPackages
            .first(where: { $0.name == "chromium" })
            .flatMap { LogicalStateScripts.parseChromiumMajor($0.version) }
    }

    var showsSetupPage: Bool { baseNeedsSetup || !claudeCache.isInstalled }

    var canCreateAccount: Bool {
        !isQuitting && Self.canCreateAccount(baseNeedsSetup: showsSetupPage, baseWorking: baseBlocksAccountActions,
                                            claudeWorking: claudeCache.isWorking)
    }

    nonisolated static func canCreateAccount(baseNeedsSetup: Bool, baseWorking: Bool = false, claudeWorking: Bool = false) -> Bool {
        !baseNeedsSetup && !baseWorking && !claudeWorking
    }

    /// Welcome page's inline status while both action buttons are disabled.
    var welcomeDisabledReason: String? {
        guard !canCreateAccount else { return nil }
        if isQuitting { return "cchouse 正在退出" }
        if baseBlocksAccountActions { return "正在准备，完成后可用" }
        if claudeCache.isWorking { return "正在下载 Claude Code，完成后可用" }
        if baseNeedsSetup { return "准备未完成" }
        if !claudeCache.isInstalled { return "Claude Code 未下载" }
        return nil
    }

    /// 新建账号's tooltip (sidebar and welcome page): the shortcut, or why it is off right now.
    var newAccountHelp: String { accountEntryHelp(.new) }

    /// 从备份恢复…'s tooltip on the welcome page: its own menu shortcut, not 新建's (#234).
    var restoreBackupHelp: String { accountEntryHelp(.restore) }

    private func accountEntryHelp(_ mode: AccountEntryMode) -> String {
        Self.accountEntryHelp(mode, quitting: isQuitting, baseNeedsSetup: baseNeedsSetup, claudeMissing: !claudeCache.isInstalled,
                              baseWorking: baseBlocksAccountActions, claudeWorking: claudeCache.isWorking)
    }

    nonisolated static func accountEntryHelp(_ mode: AccountEntryMode, quitting: Bool, baseNeedsSetup: Bool, claudeMissing: Bool,
                                             baseWorking: Bool, claudeWorking: Bool) -> String {
        let verb = mode == .restore ? "恢复" : "新建"
        if quitting { return "cchouse 正在退出" }
        if baseWorking { return "正在准备，完成后可\(verb)" }
        if claudeWorking { return "正在下载 Claude Code，完成后可\(verb)" }
        if baseNeedsSetup { return "准备未完成" }
        if claudeMissing { return "Claude Code 未下载，完成准备后可\(verb)" }
        return mode == .restore ? "从备份恢复环境（⇧⌘R）" : "新建环境（⌘N）"
    }

    func newAccount(prefill: String? = nil) {
        showAccountEntry(.new, prefill: prefill)
    }

    func restoreBackup() {
        showAccountEntry(.restore)
    }

    func canShowAccountEntry(_ mode: AccountEntryMode) -> Bool {
        guard canCreateAccount, dialog == nil else { return false }
        if case .accountEntry? = sheet { return mode == .restore }
        return sheet == nil
    }

    private func showAccountEntry(_ mode: AccountEntryMode, prefill: String? = nil) {
        guard canShowAccountEntry(mode) else { return }
        // The presented sheet owns the mode and both drafts until it closes; ⇧⌘R on its 新建 page
        // asks it to switch to 恢复 in place (it ignores the request on any later page).
        if case .accountEntry? = sheet {
            accountEntryRestoreRequest += 1
            return
        }
        sheet = .accountEntry(mode, prefill: prefill)
    }

    func prepareRuntimeOnFirstWindow() {
        guard !isQuitting, !didCheckRuntimeAtFirstWindow else { return }
        didCheckRuntimeAtFirstWindow = true
        let spec = SetupScreenSpec.derive(.init(surface: .page, needsSetup: showsSetupPage,
                                               paused: baseSetup.downloadPaused))
        if spec.autoStart && runtimes.isEmpty {
            startRuntimePreparation(automatic: true)
        } else if baseAvailable, refreshHostDiskSpace() == .normal, RuntimeFreshness.canAutoUpgrade(installed: baseInfo, to: baseSetup.manifest) {
            baseSetup.startBackgroundIfNeeded()
        }
    }

    var runtimeUpdateRefusal: String? {
        if runtimes.contains(where: { $0.operation != nil || $0.pluginBeingEdited != nil }) {
            return "请等待环境操作完成"
        }
        return runtimes.contains { $0.vmState != .stopped } ? "有环境在运行，请先关机" : nil
    }

    func startRuntimePreparation(automatic: Bool = false) {
        guard !isQuitting, !baseSetup.isWorking, !claudeCache.isWorking else { return }
        if let runtimeUpdateRefusal { showToast(runtimeUpdateRefusal); return }
        baseSetup.start(allowNonForwardBaseReplacement: !automatic)
    }

    func retryBackgroundBaseUpdate() {
        guard !isQuitting else { return }
        baseSetup.retryBackgroundUpdate()
    }

    func openBaseSetup() {
        sheet = .baseSetup
    }

    private func setupFinished(_ ok: Bool, background: Bool) {
        baseInfo = store.baseInfo
        refreshDiskUsage()
        guard ok, !isQuitting else { return }
        if !background {
            if sheet?.id == Sheet.baseSetup.id { sheet = nil }
            showToast("准备完成")
        }
    }

    /// 下载 / 重试 / 检查更新: fetches the latest Claude Code over the Mac's own network.
    func downloadClaudeCode() {
        guard !baseNeedsSetup, !baseBlocksAccountActions, !claudeCache.isWorking else { return }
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
            showToast("Claude Code 已就绪（\(version)），所有环境共用")
        } else if before != version {
            showToast("Claude Code 已更新到 \(version)")
        } else {
            showToast("Claude Code 已是最新（\(version)）")
        }
    }

    // MARK: cch CLI

    func refreshCLI() { cliStatus = cliInstallerProvider().status }
    func clearCLIError() { cliError = nil }

    /// Installs both CLI links and repairs administrator installs in place.
    func installCLI() {
        guard !cliBusy else { return }
        cliError = nil
        let inst = cliInstallerProvider()
        if case .stale(let at) = inst.status, at == CLIInstaller.systemLink,
           access("/usr/local/bin", W_OK) != 0 {
            installCLIAsAdmin()
            return
        }
        do {
            let at = try inst.install()
            refreshCLI()
            showToast("已安装 cch → \(at)")
        } catch {
            refreshCLI()
            cliError = UserErrorFormatter.prefixed("启用终端命令失败", error)
        }
    }

    /// /usr/local/bin through the administrator prompt (when it is not writable for this user).
    func installCLIAsAdmin() {
        guard !cliBusy else { return }
        cliError = nil
        guard let bundled = cliInstallerProvider().bundled else {
            cliError = "请在 cchouse 应用内启用终端命令。"
            return
        }
        cliBusy = true
        let runner = cliPrivilegedRunner
        cliTask = Task { @MainActor [weak self] in
            defer {
                self?.cliBusy = false
                self?.cliTask = nil
            }
            do {
                try await runner(bundled)
                guard let self else { return }
                self.refreshCLI()
                self.showToast("已安装 cch → \(CLIInstaller.systemLink)")
            } catch {
                guard let self else { return }
                self.refreshCLI()
                self.cliError = UserErrorFormatter.prefixed("启用终端命令失败", error)
            }
        }
    }

    func uninstallCLI() {
        guard !cliBusy else { return }
        cliError = nil
        let left = cliInstallerProvider().uninstall()
        if !Set(left).isDisjoint(with: [CLIInstaller.systemLink, CLIInstaller.systemClaudeLink]) {
            cliBusy = true
            let runner = cliPrivilegedRunner
            cliTask = Task { @MainActor [weak self] in
                defer {
                    self?.cliBusy = false
                    self?.cliTask = nil
                }
                do {
                    try await runner(nil)
                    guard let self else { return }
                    self.refreshCLI()
                    self.showToast("已移除 cch 命令行工具")
                } catch {
                    guard let self else { return }
                    self.refreshCLI()
                    self.cliError = UserErrorFormatter.prefixed("移除终端命令失败", error)
                }
            }
            return
        }
        refreshCLI()
        showToast("已移除 cch 命令行工具")
    }

    // MARK: tabs & power

    var visibleTabs: [Tab] {
        Self.workspaceTabs(hasInstalledApplication: selected.map { desktopPresentation(for: $0).installed != nil } ?? false)
    }

    nonisolated static func workspaceTabs(hasInstalledApplication: Bool) -> [Tab] {
        hasInstalledApplication ? Tab.allCases : Tab.standard
    }

    var visibleTab: Tab {
        Self.visibleTab(tab, lifecycleRefusal: selected?.lifecycleRefusal, tabs: visibleTabs)
    }

    func canSelectWorkspaceTab(_ tab: Tab) -> Bool {
        guard visibleTabs.contains(tab), !isQuitting else { return false }
        if tab == .application, selected?.vmState == .stopping || dialog != nil { return false }
        return Self.canSelectTab(tab, hasAccount: selected != nil, lifecycleRefusal: selected?.lifecycleRefusal,
                                 sheetOpen: sheet != nil)
    }

    private func reconcileWorkspaceTabs() {
        if let id = serviceID, let rt = selected,
           rt.lifecycleRefusal != nil || sidebarServices(for: rt)?.contains(where: { $0.id == id }) == false {
            serviceID = nil
        }
        let tabs = visibleTabs
        if tabs != lastWorkspaceTabs {
            selected?.vmView?.invalidateShortcutRouting()
            lastWorkspaceTabs = tabs
        }
        if !tabs.contains(tab) || (tab == .application && (selected?.isResetting == true || selected?.vmState == .stopping)) {
            tab = .overview
        }
        // The guest page went away without a tab click (shutdown, an account operation): its input bar goes too.
        if imeVisible, visibleTab == .overview || selected?.vmState != .running { imeVisible = false }
        if selected?.lifecycleRefusal != nil { desktopCoordinator.cancelFocusRequest() }
        hostHooks.updateWorkspaceMenu()
    }

    /// Browser/terminal on a stopped account boots it first (design: 正在启动 …).
    /// `byUser: false` for app-initiated switches (they must not count as a clipboard gesture).
    func setTab(_ t: Tab, byUser: Bool = true, focusGuest: Bool = true) {
        guard !isQuitting, visibleTabs.contains(t) else { return }
        if t == .application, !canSelectWorkspaceTab(t) { return }
        if t != .overview, let rt = selected, !lifecycleAllowed(rt) { return }
        if byUser {
            navigationGeneration &+= 1
            desktopCoordinator.clearLaunchNavigation()
        }
        tab = t
        imeVisible = false
        guard let rt = selected else { return }
        if byUser {
            noteUserGesture(rt)
            desktopCoordinator.recordTabChoice(t, in: rt)
        }
        // A pending fixed node would only be refused: its page asks for the node instead (绑定节点).
        if t == .browser || t == .terminal {
            if rt.vmState == .stopped, rt.lifecycleRefusal == nil, !NodeWizard.needsBinding(rt) {
                if !byUser || !requestDesktopGrant(rt, action: .workspace) {
                    startFromInterface(rt, announce: false)
                }
            }
        }
        if t == .terminal { rt.terminal.openIfNeeded() }
        if (t == .browser || t == .application), let v = rt.vmView {
            DispatchQueue.main.async { [weak self, weak rt, weak v] in
                guard let self, let rt, let v else { return }
                _ = self.focusWorkspaceViewIfAllowed(v, for: rt, targetTab: t)
            }
        }
        if focusGuest { desktopCoordinator.focusDesktopWorkspace(t, in: rt) }
        else { desktopCoordinator.cancelFocusRequest() }
    }

    /// 视图 ⌘1–⌘3: needs a selected account and no open sheet; 浏览器 / 终端 also need an account that admits work.
    /// The tab actually on screen: an account operation pins the workspace to 概览.
    nonisolated static func visibleTab(_ tab: Tab, lifecycleRefusal: String?, tabs: [Tab] = Tab.standard) -> Tab {
        lifecycleRefusal == nil && tabs.contains(tab) ? tab : .overview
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

    // MARK: desktop apps (DesktopAppCoordinator)

    typealias DesktopFirstInstallTarget = DesktopAppCoordinator.DesktopFirstInstallTarget

    func desktopPresentation(for rt: AccountRuntime) -> AccountDesktopApps.Presentation {
        desktopCoordinator.desktopPresentation(for: rt)
    }

    var desktopHostVersion: () -> String = { ExtensionsCatalog.appVersion }

    /// Whether the overview「扩展」card should display the desktop app row for `rt`.
    func desktopRowVisible(for rt: AccountRuntime) -> Bool { desktopCoordinator.desktopRowVisible(for: rt) }

    func desktopRow(for rt: AccountRuntime) -> (name: String, spec: DesktopAppRowSpec)? {
        desktopCoordinator.desktopRow(for: rt)
    }

    func recheckDesktopCatalog(for rt: AccountRuntime) { desktopCoordinator.recheckDesktopCatalog(for: rt) }

    func retryAccountUpgrade(for rt: AccountRuntime) { desktopCoordinator.retryAccountUpgrade(for: rt) }

    func revealUpgradeLog(for rt: AccountRuntime) { desktopCoordinator.revealUpgradeLog(for: rt) }

    /// Read-only precondition check shared by `requestDesktopOpen` and `DesktopExtensionsCatalog.handoffFirstInstall`.
    func desktopFirstInstallTarget(for rt: AccountRuntime) -> DesktopFirstInstallTarget? {
        desktopCoordinator.desktopFirstInstallTarget(for: rt)
    }

    func requestDesktopOpen(_ rt: AccountRuntime) { desktopCoordinator.requestDesktopOpen(rt) }

    func acceptDesktopOpen(_ prompt: DesktopOpenPrompt, install: Bool) {
        desktopCoordinator.acceptDesktopOpen(prompt, install: install)
    }

    func waitForDesktopOpen(_ rt: AccountRuntime, vm: UUID, action: UUID, until deadline: ContinuousClock.Instant,
                            sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async -> Void) async throws {
        try await desktopCoordinator.waitForDesktopOpen(rt, vm: vm, action: action, until: deadline, sleepUntil: sleepUntil)
    }

    func openDesktop(_ rt: AccountRuntime, replacing selection: DesktopArtifactStore.Selection?,
                     restartForDesktop: Bool = false,
                     expectSystemUpgrade: Bool = false,
                     sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async -> Void = {
                         try? await Task.sleep(until: $0, clock: .continuous)
                     }) {
        desktopCoordinator.openDesktop(rt, replacing: selection, restartForDesktop: restartForDesktop,
                                       expectSystemUpgrade: expectSystemUpgrade, sleepUntil: sleepUntil)
    }

    func exitDesktop(_ rt: AccountRuntime) { desktopCoordinator.exitDesktop(rt) }

    func markDesktopReinstall(_ id: AccountID) { desktopCoordinator.markDesktopReinstall(id) }

    func performDesktopRemedy(_ remedy: DesktopAppRowSpec.Remedy, for rt: AccountRuntime) {
        desktopCoordinator.performDesktopRemedy(remedy, for: rt)
    }

    func capacityWarning(for rt: AccountRuntime) -> DesktopSpaceFailure? { desktopCoordinator.capacityWarning(for: rt) }

    func recheckDesktopCapacity(_ rt: AccountRuntime, warning: DesktopSpaceFailure,
                                retryDelay: Duration = .seconds(5)) async {
        await desktopCoordinator.recheckDesktopCapacity(rt, warning: warning, retryDelay: retryDelay)
    }


    func powerToggle(_ rt: AccountRuntime) {
        guard canPresentGlobalSheet, runtime(rt.id) === rt else { return }
        if rt.vmState != .stopped { requestPowerAction(.shutdown, for: rt); return }
        if let reason = rt.powerControl.startRefusal { showToast(reason); return }
        if !requestDesktopGrant(rt, action: .power) { startFromInterface(rt, announce: true) }
    }

    /// The switch beside the environment name: `powerToggle`, except that an unbound environment goes straight to binding.
    func powerSwitch(_ rt: AccountRuntime) {
        guard canPresentGlobalSheet, runtime(rt.id) === rt, !rt.powerControl.switchBusy else { return }
        if rt.vmState == .stopped, NodeWizard.needsBinding(rt), rt.overview.isEnabled(.network) {
            sheet = .replaceNode(rt)
            return
        }
        powerToggle(rt)
    }

    @discardableResult
    func requestDesktopGrant(_ rt: AccountRuntime, action: DesktopGrantPrompt.Action) -> Bool {
        guard !isQuitting, runtime(rt.id) === rt, canPresentGlobalSheet else { return false }
        rt.desktopApps.refreshRegistration()
        guard let grant = rt.desktopApps.presentation.grant, rt.lifecycleRefusal == nil,
              action == .overview || !grant.previous.apps.isEmpty else { return false }
        dialog = .desktopGrant(.init(runtime: rt, grant: grant, action: action, running: rt.vmState != .stopped))
        return true
    }

    func acceptDesktopGrant(_ prompt: DesktopGrantPrompt, allow: Bool) {
        let rt = prompt.runtime
        guard !isQuitting, runtime(rt.id) === rt, sheet == nil else { return }
        if allow {
            do { try rt.authorizeDesktop(prompt.grant) }
            catch { showToast(DesktopAppUX.grantFailure); return }
            if rt.deferredDesktopGrant != nil {
                showToast("已安排，下次关机后启用")
                return
            }
        }
        guard prompt.action != .overview, rt.vmState == .stopped else { return }
        if let reason = rt.powerControl.startRefusal { showToast(reason); return }
        startFromInterface(rt, announce: prompt.action == .power)
    }

    /// SwiftUI clears the alert binding after the button action returns.
    func presentFollowUpDialog(_ next: Dialog, for rt: AccountRuntime) {
        guard dialog != nil else { dialog = next; return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isQuitting, self.canPresentGlobalSheet, self.runtime(rt.id) === rt else { return }
            if case .lowDiskSpaceStart = next, rt.vmState != .stopped { return }
            self.dialog = next
        }
    }

    private func startFromInterface(_ rt: AccountRuntime, announce: Bool) {
        if rt.vmState == .stopped, case .critical(let bytes) = refreshHostDiskSpace() {
            presentFollowUpDialog(.lowDiskSpaceStart(rt, bytes, .environment(announce: announce)), for: rt)
            return
        }
        bootFromInterface(rt, announce: announce, confirmed: false)
    }

    func confirmLowDiskSpaceStart(_ rt: AccountRuntime, action: LowSpaceStart) {
        guard !isQuitting, sheet == nil, runtime(rt.id) === rt, rt.vmState == .stopped,
              rt.powerControl.startRefusal == nil else { return }
        switch action {
        case .environment(let announce):
            bootFromInterface(rt, announce: announce, confirmed: true)
        case .desktop:
            guard selected === rt else { return }
            desktopCoordinator.openDesktop(rt, replacing: nil, lowSpaceConfirmed: true)
        }
    }

    private func bootFromInterface(_ rt: AccountRuntime, announce: Bool, confirmed: Bool) {
        rt.start(lowSpaceConfirmed: confirmed) { [weak self, weak rt] result in
            guard let self, let rt, !isQuitting, runtime(rt.id) === rt else { return }
            switch result {
            case .success: if announce { showToast("\(rt.config.displayName) 已就绪") }
            case .failure(let error):
                // Startup errors and guest timeouts already have a persistent workspace banner.
                if !(error is CancellationError), rt.lastError == nil, rt.guestStartupError == nil, rt.vmState == .stopped {
                    showToast(UserErrorFormatter.message(error))
                }
            }
        }
    }

    func restart(_ rt: AccountRuntime) {
        requestPowerAction(.restart, for: rt)
    }

    func shutdown(_ rt: AccountRuntime) {
        requestPowerAction(.shutdown, for: rt)
    }

    private func requestPowerAction(_ action: ActiveTerminalAction, for rt: AccountRuntime) {
        guard canPresentGlobalSheet, runtime(rt.id) === rt else { return }
        if let reason = rt.powerControl.refusal(for: action) { showToast(reason); return }
        if action == .shutdown, rt.canCancelBrowser {
            rt.stop()
            return
        }
        guard let vm = rt.readyVM else { showToast("环境状态已变化，请重试"); return }
        if rt.hasActiveTerminal { dialog = .activeTerminal(rt, action, vm: vm) }
        else { performPowerAction(action, for: rt, vm: vm) }
    }

    func performPowerAction(_ action: ActiveTerminalAction, for rt: AccountRuntime, vm: UUID) {
        guard sheet == nil else { return }
        if let dialog {
            guard case .activeTerminal(let target, let pending, let original) = dialog,
                  target === rt, pending == action, original == vm else { return }
        }
        guard runtime(rt.id) === rt, rt.readyVM == vm else {
            showToast("环境状态已变化，请重试")
            return
        }
        if let reason = rt.powerControl.refusal(for: action) { showToast(reason); return }
        switch action {
        case .shutdown:
            let accepted = rt.stop { [weak self] in
                guard let self, !rt.stopWedged else { return }
                self.showToast("\(rt.config.displayName) 已关机")
            }
            if !accepted { showToast(rt.powerControl.shutdownRefusal ?? "请等待环境操作完成") }
        case .restart:
            restartConfirmed(rt)
        }
    }

    private func restartConfirmed(_ rt: AccountRuntime) {
        if case .critical = refreshHostDiskSpace() {
            showToast(HostDiskSpaceGuard.maintenanceRefusal)
            return
        }
        let label = "正在重启 \(rt.config.displayName)…"
        let accepted = rt.runStoppedOperation(.restart, onFailure: { [weak self] error in
            guard let self, !self.isQuitting, !(error is CancellationError) else { return }
            self.dialog = .error(UserErrorFormatter.prefixed("重启失败", error))
        }) { [weak self, weak rt] _ in
            guard let self, let rt, !self.isQuitting else { return }
            rt.start(bootText: label) { [weak self, weak rt] result in
                guard let self, let rt, !self.isQuitting else { return }
                switch result {
                case .success: self.showToast("\(rt.config.displayName) 已重启")
                case .failure(is AccountRuntime.GuestStartupTimeout): break
                case .failure(let error): self.dialog = .error(UserErrorFormatter.prefixed("重启失败", error))
                }
            }
        }
        guard accepted else { showToast(rt.powerControl.restartRefusal ?? "请等待环境操作完成"); return }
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

    /// One project in the terminal directory menu: the Mac folder's name over the path the shell enters.
    struct TerminalProject: Identifiable {
        var folder: AccountConfig.SharedFolder
        var name: String
        var path: String
        var unavailable: AccountRuntime.FolderUnavailable?
        var id: String { folder.id }
    }

    func terminalProjects(in rt: AccountRuntime) -> [TerminalProject] {
        rt.config.sharedFolders.map { folder in
            TerminalProject(folder: folder, name: (folder.hostPath as NSString).lastPathComponent,
                            path: projectGuestPath(folder, in: rt), unavailable: rt.folderUnavailable(folder))
        }
    }

    func canOpenOverviewProject(_ folder: AccountConfig.SharedFolder, in rt: AccountRuntime) -> Bool {
        selected === rt && canPresentGlobalSheet && canSelectWorkspaceTab(.terminal)
            && rt.config.sharedFolders.contains(folder) && rt.vmState != .stopping
            && !NodeWizard.needsBinding(rt) && (rt.vmState != .stopped || rt.powerControl.startRefusal == nil)
    }

    /// Choose the directory before setTab can open the default shell. A busy shell stays untouched.
    func openOverviewProject(_ folder: AccountConfig.SharedFolder, in rt: AccountRuntime) -> TerminalSession.ChangeDirectoryOutcome {
        guard canOpenOverviewProject(folder, in: rt) else { return .refused }
        let result = openTerminalProject(folder, in: rt)
        // Keep the requested directory for 「新开终端」 without reopening an ended connection.
        if result == .needsNewTerminal { rt.terminal.cwd = projectGuestPath(folder, in: rt) }
        if result == .opened || result == .needsNewTerminal { setTab(.terminal) }
        return result
    }

    /// Re-checked at the click: a folder that became unusable since the menu opened keeps the current directory.
    @discardableResult
    func openTerminalProject(_ folder: AccountConfig.SharedFolder, in rt: AccountRuntime) -> TerminalSession.ChangeDirectoryOutcome {
        let name = (folder.hostPath as NSString).lastPathComponent
        if let reason = rt.folderUnavailable(folder) {
            showToast("「\(name)」\(reason.label)，终端仍在原目录")
            return .refused
        }
        return changeTerminalDirectory(projectGuestPath(folder, in: rt), in: rt, displayName: name)
    }

    /// Changes the terminal directory (#549): a live or connecting terminal is never typed into; the
    /// menu offers the `cd` command for the user to copy (`.copyCommand`), the pasteboard is untouched here.
    @discardableResult
    func changeTerminalDirectory(_ guestPath: String, in rt: AccountRuntime, displayName: String? = nil) -> TerminalSession.ChangeDirectoryOutcome {
        let outcome = rt.terminal.requestChangeDirectory(guestPath)
        switch outcome {
        case .invalidPath: dialog = .error("无法进入「\(displayName ?? guestPath)」，终端仍在原目录")
        case .needsNewTerminal: showToast("上次会话已结束，请先点「新开终端」")
        case .opened, .copyCommand, .refused: break
        }
        return outcome
    }

    /// The directory menu's explicit 「复制命令」.
    @discardableResult
    func copyTerminalDirectoryCommand(_ command: String) -> Bool {
        guard copyTerminalText(command) else { return false }
        showToast("已复制 cd 命令，回到命令提示符后粘贴")
        return true
    }

    /// Writes the terminal menu's text to the pasteboard. Tests swap in a recorder so they never touch
    /// the system pasteboard.
    var copyTerminalText: (String) -> Bool = { CCCopyLink.copyText($0) }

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
        let rt = AccountRuntime(config: config, store: store)
        wire(rt)
        runtimes.append(rt)
        selectedID = rt.id
        normalizeDefault()
        return rt
    }

    func presentRenameSheet(for rt: AccountRuntime) {
        guard canPresentGlobalSheet, runtime(rt.id) === rt, rt.powerControl.renameRefusal == nil else { return }
        sheet = .renameAccount(rt)
    }

    @discardableResult
    func renameAccount(_ rt: AccountRuntime, to rawDisplayName: String) throws -> AccountConfig {
        guard !isQuitting else { throw AccountStore.StoreError.quitting }
        guard runtime(rt.id) === rt else { throw AccountStore.StoreError.notFound(rt.id) }
        let committed = try rt.rename(to: rawDisplayName)
        anyChange.send()
        return committed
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
            if toast { showToast("已将 \(rt.config.displayName) 设为默认环境（cch claude）") }
        } catch {
            dialog = .error(UserErrorFormatter.prefixed("设为默认环境失败", error))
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

    /// A damaged extension settings file is repaired only after its own confirmation; anything
    /// that cannot be attributed to this account is left in place with recovery guidance.
    func delete(_ rt: AccountRuntime, repairing repair: AccountStore.PluginSettingsRepair? = nil) {
        guard lifecycleAllowed(rt) else { return }
        let lease: PluginArtifactStore.LibraryLease
        do {
            try store.ensureLayout()
            lease = try PluginArtifactStore(paths: store.paths).tryLibraryLock()
            let next: Dialog?
            switch repair == nil ? store.diagnosePluginSettings(rt.id) : .readable {
            case .readable: next = nil
            case .repairable(let plan): next = .repairPluginSettings(rt, plan)
            case .permissionDenied: next = .recoveryError(PluginSettingsFault.permissionDenied.deleteFailure)
            case .unprovable: next = .recoveryError(PluginSettingsFault.unprovable.deleteFailure)
            }
            if let next {
                if case .recoveryError = next { recoveryAccountIDs = [rt.id] }
                // Called from the delete alert's action: present after that alert has been dismissed.
                DispatchQueue.main.async { [weak self] in self?.dialog = next }
                return
            }
        } catch {
            dialog = .error("删除失败：\(PluginManager.errorMessage(error))")
            return
        }
        let name = rt.config.displayName
        rt.runStoppedOperation(.delete, onFailure: { [weak self] error in
            guard let self, !self.isQuitting, !(error is CancellationError) else { return }
            self.dialog = .error(UserErrorFormatter.prefixed("删除失败", error))
        }) { [weak self, weak rt] owner in
            guard let self, let rt else { return }
            var cleanupError: AccountStore.StoreError?
            if let repair { try self.store.repairPluginSettings(repair, owner: owner, libraryLease: lease) }
            do { try self.store.delete(rt.id, owner: owner, libraryLease: lease) }
            catch let error as AccountStore.StoreError {
                guard case .deleteCleanup = error else { throw error }
                cleanupError = error
            }
            rt.finishOperation(owner)
            rt.browserOpened = false
            self.forgetSidebarPreferences(for: rt)
            self.runtimes.removeAll { $0.id == rt.id }
            self.baseSetup?.notifyResourceAvailabilityChanged()
            self.bag[rt.id] = nil
            self.clipboardOAuthCoordinator.forgetSession(rt.id)
            self.clipboardPaused.remove(rt.id)
            self.gatewayRestartRequired.remove(rt.id)
            self.desktopActions[ObjectIdentifier(rt)] = nil
            self.desktopCapacity[ObjectIdentifier(rt)] = nil
            self.desktopReinstallAccounts.remove(rt.id)
            // The user may be on another environment's page by the time this one is gone.
            if self.selectedID == rt.id {
                self.selectedID = self.runtimes.first?.id
                self.tab = .overview
            }
            self.normalizeDefault()
            if let cleanupError { self.dialog = .error(String(describing: cleanupError)) }
            else { self.showToast("已删除 \(name)") }
        }
    }

    func reset(_ rt: AccountRuntime) {
        if case .critical = refreshHostDiskSpace() {
            presentFollowUpDialog(.error(HostDiskSpaceGuard.cloneRefusal), for: rt)
            return
        }
        guard lifecycleAllowed(rt), baseAvailable, !baseBlocksAccountActions else { return }
        let hadDesktopApp = desktopPresentation(for: rt).installed != nil
        let reportFailure: (Error) -> Void = { [weak self] error in
            guard let self, !self.isQuitting, !(error is CancellationError) else { return }
            self.showAccountRecoveryError(rt.id, message: UserErrorFormatter.prefixed("重置失败", error))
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
                if hadDesktopApp { self.markDesktopReinstall(rt.id) }
                self.desktopActions[ObjectIdentifier(rt)] = nil
                self.desktopCapacity[ObjectIdentifier(rt)] = nil
                if self.selected === rt { self.tab = .overview }
                rt.start(owner: owner) { [weak self = self, weak rt = rt] result in
                    guard let rt, rt.operation == owner else { return }
                    rt.finishOperation(owner)
                    switch result {
                    case .success, .failure(is AccountRuntime.GuestStartupTimeout):
                        self?.showToast("\(rt.config.displayName) 已重置")
                    case .failure(let error): self?.dialog = .error(UserErrorFormatter.prefixed("已重置，启动失败", error))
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

    static func diagnosticsAccountState(for rt: AccountRuntime) -> DiagnosticsExporter.AccountState {
        DiagnosticsExporter.AccountState(
            config: rt.config,
            vmState: "\(rt.vmState)",
            netConnected: rt.netConnected,
            lastError: rt.lastError,
            networkError: rt.networkError,
            claudeLoggedIn: rt.claude?.login,
            claudePlan: rt.claude?.plan,
            recentXrayFailures: rt.mode == .fixedNode ? rt.recentXrayFailures : nil,
            gatewayWeakNetwork: rt.mode == .fixedNode ? rt.gatewayWeakNetworkDiagnostics() : nil
        )
    }

    func exportDiagnostics() {
        guard canPresentGlobalSheet else { return }
        maintenance.exportDiagnostics(
            collectAccounts: { [weak self] in
                self?.runtimes.map(Self.diagnosticsAccountState(for:)) ?? []
            },
            secretStore: store.secrets.kind,
            window: hostHooks.mainWindow()
        )
    }

    func refreshDiskUsage() {
        maintenance.refreshUsage(accounts: runtimes.map { ($0.id, $0.config.displayName) })
    }

    // MARK: folders

    /// 「＋ 添加」: straight to the native folder chooser; the alias is generated (unique among the account's
    /// folders) and the folder is added — sensitive locations still stop at the confirmation alert.
    func pickFolder(for rt: AccountRuntime, in window: NSWindow? = nil) {
        chooseFolder(for: rt, in: window ?? hostHooks.mainWindow()) { [weak self, weak rt] snap in
            guard let self, let rt, let snap else { return }
            let alias = FolderPolicy.shareName(for: snap.realPath, existing: rt.config.sharedFolders.map(\.shareName))
            self.confirmFolder(snap, alias: alias, to: rt)
        }
    }

    static let folderChooserAccessMessage = "环境可读写所选文件夹。"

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
                    self.dialog = .error(w.message); completion(nil); return
                }
                completion(snap)
            } catch {
                self.dialog = .error(UserErrorFormatter.message(error)); completion(nil)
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
           rt.config.sharedFolders.contains(where: { $0.hostPath == snap.realPath && $0.approves(snap) }) {
            showToast("已在列表中"); return false
        }
        // A second record would come with a new name and read-write access. Reauthorizing keeps the record.
        let recorded = rt.config.sharedFolders.filter { $0.hostPath == snap.realPath }
        if let replaced = recorded.first, !recorded.contains(where: { $0.approves(snap) }) {
            let name = (replaced.hostPath as NSString).lastPathComponent
            // Earlier versions did add a second record. Neither can be reauthorized while the other exists.
            dialog = .error(recorded.count > 1
                ? "「\(name)」在列表中有多条记录。请对照终端路径移除多余的，再点保留那条右侧的「重新授权」。"
                : "「\(name)」已在列表中，需要重新授权。请点它右侧的「重新授权」，名称和读写权限不变。")
            Task { await rt.refreshFolderIdentities() }
            return false
        }
        let sensitive = FolderPolicy.warning(for: snap, dataRoot: store.paths.root.path)
        if let sensitive, sensitive.isBlocking { dialog = .error(sensitive.message); return false }
        if rt.config.samePath, let issue = SamePathPolicy.validateCandidate(snap.realPath, existing: rt.config.sharedFolders) {
            dialog = .error(issue.description)
            return false
        }
        if let warning = OverviewSpec.FolderWarning(sensitive: sensitive, connected: rt.hasConnectedTerminal(in: control)) {
            dialog = .folderWarning(rt, snapshot: snap, warning: warning, alias: alias)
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
        } catch { dialog = .error(UserErrorFormatter.message(error)) }
    }

    private func samePathFolderChangeNotice(_ rt: AccountRuntime) -> String? {
        rt.config.samePath && rt.hasActiveTerminalSessions
            ? "项目文件夹已更新；已打开的终端会话请重新 cd 或重开会话" : nil
    }

    func notifySamePathFolderChange(_ rt: AccountRuntime) {
        if let message = samePathFolderChangeNotice(rt) { showToast(message) }
    }

    @discardableResult
    func addFolder(_ snap: FolderSnapshot, to rt: AccountRuntime, sensitiveAck: Bool = false, alias: String? = nil) -> Bool {
        if rt.config.samePath, let issue = SamePathPolicy.validateCandidate(snap.realPath, existing: rt.config.sharedFolders) {
            presentFollowUpDialog(.error(issue.description), for: rt)
            return false
        }
        do {
            let f = try rt.addFolder(snap, sensitiveAck: sensitiveAck, alias: alias)
            if rt.hasConnectedTerminal(in: control) {
                showToast(AttachCwd.reopenNotice, duration: 5)
            } else {
                showToast(samePathFolderChangeNotice(rt) ?? "已添加 \(FolderPolicy.guestDisplay(projectGuestPath(f, in: rt)))")
            }
            return true
        } catch FolderCheckError.changed(let path) {
            // Not in the list yet, so there is nothing to reauthorize.
            presentFollowUpDialog(.error("文件夹「\((path as NSString).lastPathComponent)」刚被替换或移动，没有共享。请重新添加。"), for: rt)
            return false
        } catch {
            presentFollowUpDialog(.error(UserErrorFormatter.prefixed("添加失败", error)), for: rt)
            return false
        }
    }

    func removeFolder(_ folder: AccountConfig.SharedFolder, from rt: AccountRuntime) {
        let before = rt.config.sharedFolders
        guard let idx = before.firstIndex(of: folder) else { return }
        var after = before
        after.remove(at: idx)
        do { try rt.setFolders(after) } catch { dialog = .error("未能移除项目文件夹，请检查授权列表后重试。"); return }
        showToast(samePathFolderChangeNotice(rt) ?? "已移除 \(folder.shareName)", undo: { [weak self, weak rt] in
            guard let self, let rt, self.runtime(rt.id) === rt else { return }
            var restored = rt.config.sharedFolders
            if restored.contains(where: { $0.id == folder.id }) {
                self.showToast("已恢复")
                return
            }
            if restored.contains(where: { $0.shareName.lowercased() == folder.shareName.lowercased() }) {
                self.showToast("已有同名项目文件夹，未能恢复")
                return
            }
            restored.insert(folder, at: min(idx, restored.count))
            do {
                try rt.setFolders(restored)
                self.showToast(self.samePathFolderChangeNotice(rt) ?? "已撤销")
            } catch {
                self.dialog = .error("未能恢复项目文件夹，请检查授权列表后重新添加。")
            }
        })
    }

    /// 概览「扩展」 启动 switch (PluginCoordinator).
    func setPlugin(_ id: String, enabled: Bool, for rt: AccountRuntime) {
        pluginCoordinator.setPlugin(id, enabled: enabled, for: rt)
    }

    // MARK: toast

    func showToast(_ message: String, undo: (() -> Void)? = nil, duration: TimeInterval? = nil) {
        toast = Toast(message: message, undo: undo)
        toastTimer?.invalidate()
        let timeout = duration ?? (undo == nil ? 2.2 : 4.5)
        toastTimer = mainTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            self?.toast = nil
        }
    }

    func setToastHovered(_ hovered: Bool) {
        guard let current = toast, current.undo != nil else { return }
        toastTimer?.invalidate()
        if hovered {
            toastTimer = nil
        } else {
            let toastID = current.id
            toastTimer = mainTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
                if self?.toast?.id == toastID { self?.toast = nil }
            }
        }
    }

    // MARK: clipboard bridge & OAuth (ClipboardOAuthCoordinator)

    /// Supply a continuation only for a queued paste key. Focus and timer pushes are automatic.
    func pushHostClipboard(to rt: AccountRuntime, beforePaste: (() -> Void)?) {
        clipboardOAuthCoordinator.pushHostClipboard(to: rt, beforePaste: beforePaste)
    }

    func sendHostClipboard(to rt: AccountRuntime, context: ClipboardPolicy.Context, pasteboard: NSPasteboard,
                           completion: (() -> Void)?) {
        clipboardOAuthCoordinator.sendHostClipboard(to: rt, context: context, pasteboard: pasteboard, beforePaste: completion)
    }

    /// A real user click / key in `rt`'s browser view (GuestDisplayView), or a user tab choice.
    func noteUserGesture(_ rt: AccountRuntime) {
        desktopCoordinator.noteUserGesture(for: rt)
        clipboardOAuthCoordinator.noteUserGesture(rt)
    }

    /// 「在终端中登录」 (#17, #233).
    func loginInTerminal(_ rt: AccountRuntime) { clipboardOAuthCoordinator.loginInTerminal(rt) }

    /// Browser notice actions (Issue #551): view the guest browser, go back to the terminal by hand, or dismiss.
    func viewOpenedBrowser(_ rt: AccountRuntime) { clipboardOAuthCoordinator.viewOpenedBrowser(rt) }
    func returnToTerminal(from rt: AccountRuntime) { clipboardOAuthCoordinator.returnToTerminal(from: rt) }
    func dismissBrowserOpened(_ rt: AccountRuntime) { clipboardOAuthCoordinator.dismissBrowserOpened(rt) }

    /// Links clicked in the built-in terminal open in the guest browser.
    func openTerminalLink(_ url: String, from rt: AccountRuntime) { clipboardOAuthCoordinator.openTerminalLink(url, from: rt) }
    func showGuestBrowser(for rt: AccountRuntime) { clipboardOAuthCoordinator.showGuestBrowser(for: rt) }


    // MARK: IME bar (⌘⇧I)

    /// The bar needs a guest page (浏览器 or a desktop app) that nothing covers: no boot overlay, network scrim or sheet.
    var canUseIME: Bool {
        guard let rt = selected, canPresentGlobalSheet, rt.vmState == .running, !rt.showsGuestNetworkScrim else { return false }
        return rt.workspaceBootOverlay(for: visibleTab) == nil
            && GuestDisplayHostCoordinator.isDisplayBranchActive(for: rt, tab: visibleTab)
    }

    func toggleIME() {
        if imeVisible {
            closeIME()
            return
        }
        guard canUseIME else { return }
        imeVisible = true
    }

    func closeIME() {
        imeVisible = false
        if let rt = selected, let v = rt.vmView,
           visibleTab == .browser || visibleTab == .application {
            _ = focusWorkspaceViewIfAllowed(v, for: rt, targetTab: visibleTab)
        }
    }

    func sendIME(_ text: String) {
        guard let rt = selected, rt.lifecycleRefusal == nil, !text.isEmpty else { return }
        imeVisible = false
        rt.guest.send(.pasteText(text)) { [weak self, weak rt] r in
            guard let self, let rt, self.selected === rt,
                  self.visibleTab == .browser || self.visibleTab == .application,
                  rt.lifecycleRefusal == nil else { return }
            if case .failure(let e) = r { self.dialog = .error("输入失败：\(e)") }
            if let v = rt.vmView {
                _ = self.focusWorkspaceViewIfAllowed(v, for: rt, targetTab: self.visibleTab)
            }
        }
    }

    // MARK: unified workspace focus guard

    private static func isResponder(_ responder: NSResponder?, inSubtreeOf view: NSView) -> Bool {
        guard let responderView = responder as? NSView else { return false }
        return responderView === view || responderView.isDescendant(of: view)
    }

    @discardableResult
    private func focusViewIfAllowed(_ view: NSView) -> Bool {
        guard !imeVisible, sheet == nil, dialog == nil,
              view.superview != nil,
              let window = view.window,
              window.attachedSheet == nil else {
            return false
        }
        if Self.isResponder(window.firstResponder, inSubtreeOf: view) {
            return true
        }
        guard window.makeFirstResponder(view) else { return false }
        return Self.isResponder(window.firstResponder, inSubtreeOf: view)
    }

    @discardableResult
    func focusWorkspaceViewIfAllowed(_ view: NSView, for rt: AccountRuntime, targetTab: Tab) -> Bool {
        guard selected === rt, rt.lifecycleRefusal == nil, visibleTab == targetTab else { return false }
        switch targetTab {
        case .browser, .application:
            guard GuestDisplayHostCoordinator.isDisplayBranchActive(for: rt, tab: targetTab) else {
                return false
            }
        case .terminal:
            guard rt.vmState != .stopped else { return false }
        case .overview:
            return false
        }
        return focusViewIfAllowed(view)
    }

    @discardableResult
    func focusTerminalIfAllowed(_ view: NSView, for session: TerminalSession) -> Bool {
        guard let rt = selected, rt.terminal === session else { return false }
        return focusWorkspaceViewIfAllowed(view, for: rt, targetTab: .terminal)
    }

    // MARK: prefs & quit

    // MARK: appearance (#288)

    /// The App's effective appearance as last observed; every account's guest follows it.
    private(set) var guestColorScheme = GuestColorScheme.light
    private var appearanceObservation: NSKeyValueObservation?
    /// The App whose `appearance` 偏好设置「外观」 drives; nil until AppDelegate starts the sync (tests).
    private weak var appearanceApp: NSApplication?

    /// Applies 偏好设置「外观」 and follows `effectiveAppearance`, which also changes when the system switches.
    func startAppearanceSync(_ app: NSApplication) {
        appearanceApp = app
        app.appearance = global.appearance.nsAppearance
        appearanceObservation = app.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] app, _ in
            let isDark = app.effectiveAppearance.isDark
            if Thread.isMainThread { MainActor.assumeIsolated { self?.hostAppearanceChanged(isDark: isDark) } }
            else { DispatchQueue.main.async { self?.hostAppearanceChanged(isDark: isDark) } }
        }
    }

    func hostAppearanceChanged(isDark: Bool) {
        guestColorScheme = GuestColorScheme(isDark: isDark)
        runtimes.forEach { $0.setColorScheme(guestColorScheme) }
    }

    func setAppearance(_ mode: AppearanceMode) {
        guard mode != global.appearance else { return }
        global.appearance = mode
        store.saveState(global)
        appearanceApp?.appearance = mode.nsAppearance
    }

    func setTerminalTheme(_ theme: TerminalThemeID) {
        guard theme != global.terminalTheme else { return }
        global.terminalTheme = theme
        if theme == .custom, global.terminalCustomColors == nil { global.terminalCustomColors = .initial }
        store.saveState(global)
    }

    func setTerminalCustomColors(_ colors: TerminalCustomColors) {
        guard colors != global.terminalCustomColors else { return }
        global.terminalCustomColors = colors
        store.saveState(global)
    }

    /// The built-in terminal's colors while the window shows light or dark.
    func terminalPalette(appearanceIsDark: Bool) -> TerminalPalette {
        TerminalPalette.resolve(global.terminalTheme, custom: global.terminalCustomColors, appearanceIsDark: appearanceIsDark)
    }

    func stopAll(completion: @escaping () -> Void) {
        if quitFinished { completion(); return }
        quitWaiters.append(completion)
        guard !isQuitting else { return }
        store.closeAccountWrites()
        isQuitting = true
        runtimes.forEach { $0.plugins.proxy.closeAll() }
        plugins.cancelRecovery()
        baseSetup.stop()
        claudeCache.cancel()
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let timeZoneObserver {
            NotificationCenter.default.removeObserver(timeZoneObserver)
            self.timeZoneObserver = nil
        }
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
        guard baseSetup.hasActiveWork else { completeQuit(); return }
        Task {
            await baseSetup.waitUntilStopped()
            completeQuit()
        }
    }

    func cancelAllNetworkProbes() {
        runtimes.forEach { $0.cancelAllProbes() }
    }

    private func completeQuit() {
        guard !quitFinished else { return }
        let group = DispatchGroup()
        var needsDrain = false
        for rt in runtimes {
            if rt.enqueueNetworkDrainForQuit(into: group) { needsDrain = true }
        }
        if needsDrain {
            _ = group.wait(timeout: .now() + AccountRuntime.quitNetworkDrainLimit)
        }
        shutdownControl()
        XraySupervisor.killAllChildren()
        quitFinished = true
        let waiters = quitWaiters
        quitWaiters.removeAll()
        waiters.forEach { $0() }
    }

}

/// Window and menu services AppModel needs from the App host, injected instead of reaching for
/// `AppDelegate`: AppDelegate wires `.bridging(self)` at launch; the default does nothing (tests, previews).
struct AppHostHooks {
    var updateWorkspaceMenu: @MainActor () -> Void = {}
    var mainWindow: @MainActor () -> NSWindow? = { nil }
    var showMainWindow: @MainActor () -> Void = {}
    var isAppActive: @MainActor () -> Bool = { NSApp?.isActive ?? false }
    var isMainWindowKey: (@MainActor () -> Bool)?

    @MainActor func resolvedIsMainWindowKey() -> Bool {
        isMainWindowKey?() ?? (mainWindow()?.isKeyWindow ?? false)
    }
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

extension AppearanceMode {
    /// `NSApp.appearance` for 偏好设置「外观」 (#288): nil hands the choice back to the system.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

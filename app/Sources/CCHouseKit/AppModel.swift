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

    enum Dialog: Identifiable {
        case activeTerminal(AccountRuntime, ActiveTerminalAction, vm: UUID)
        case reset(AccountRuntime)
        case delete(AccountRuntime)
        case repairPluginSettings(AccountRuntime, AccountStore.PluginSettingsRepair)
        case folderWarning(AccountRuntime, snapshot: FolderSnapshot, warning: FolderPolicy.Warning, alias: String?)
        case error(String)
        case recoveryError(String)
        case desktopOpen(DesktopOpenPrompt)
        case flagExitIP(FlagExitIPPrompt)

        var id: String {
            switch self {
            case .activeTerminal(let r, let action, let vm): return "\(action)-\(r.id)-\(vm)"
            case .reset(let r): return "reset-\(r.id)"
            case .delete(let r): return "delete-\(r.id)"
            case .repairPluginSettings(let r, _): return "repair-plugin-settings-\(r.id)"
            case .folderWarning(let r, let p, _, _): return "warn-\(r.id)-\(p.realPath)"
            case .error(let m): return "error-\(m)"
            case .recoveryError: return "recovery-error"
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
    @Published var tab: Tab = .overview {
        didSet { if oldValue != tab { desktopFocusRequest?.cancel() } }
    }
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
    @Published var desktopActions: [ObjectIdentifier: DesktopAppAction] = [:]
    @Published private var desktopCapacity: [ObjectIdentifier: DesktopSpaceFailure] = [:]
    @Published private var desktopReinstallAccounts: Set<AccountID> = []
    @Published var sheet: Sheet? {
        didSet {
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
    @Published private(set) var flaggedExitRecords: [String: FlaggedExitRecord] = [:]
    let relayPresets: RelayPresetStore
    @Published private(set) var relayPresetSummaries: [RelayPresetSummary] = []
    lazy var plugins = PluginManager(model: self)
    /// The 扩展 sheet's index, installs and removals; outlives the sheet so work continues in the background.
    lazy var extensionsCatalog = ExtensionsCatalog(model: self)
    /// Exclusive per-data-root lock, held for the life of the process (released by the kernel on exit).
    private let instanceLock: InstanceLock
    private var control: ControlServer?
    @Published private(set) var isQuitting = false
    private var quitWaiters: [() -> Void] = []
    private var quitFinished = false
    private var bag: [AccountID: Set<AnyCancellable>] = [:]
    private(set) var gatewayRestartRequired: Set<AccountID> = []
    private var desktopCatalogSink: AnyCancellable?
    private var desktopFocusRequest: DesktopFocusRequest?
    private var desktopLaunchNavigation: UUID?
    private var lastWorkspaceTabs = Tab.standard
    private var toastTimer: Timer?
    private var clipboardTimer: Timer?
    private final class ClipboardSession {
        let vm: UUID?
        var clipboard = ClipboardBridge()
        var waiters: [Int: [() -> Void]] = [:]

        init(vm: UUID?) { self.vm = vm }
    }
    private var clipboardSessions: [AccountID: ClipboardSession] = [:]
    private var oauthTimer: Timer?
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
         hostCurrentPathProvider: (@Sendable () -> NetworkChangeFilter.Signature)? = nil) throws {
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
        runtimes = loaded.configs.map { AccountRuntime(config: $0, store: store) }
        runtimes.forEach(wire)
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
        toastTimer?.invalidate()
        clipboardTimer?.invalidate()
        oauthTimer?.invalidate()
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
            try? fm.removeItem(at: runDir.appendingPathComponent(name))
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
        plugins.startRemovalRecovery()
        let server = ControlServer(path: paths.controlSocket, model: self)
        do { try server.start(); control = server } catch { NSLog("cchouse: control.sock: \(error)") }
        clipboardTimer = mainTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.clipboardTick() }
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

    func updateActivitySnapshot() -> AppUpdateActivitySnapshot {
        let accountOp = runtimes.compactMap(\.operation?.kind.relaunchActivityDescription).first
        let upgrading = runtimes.contains { $0.isUpgrading }
        let backupTransfer = activeBackupTransfers.values.first?.description
        let desktopActivity: String? = {
            if extensionsCatalog.applications.removing { return "移除桌面应用" }
            if extensionsCatalog.applications.progress != nil { return "安装桌面应用" }
            for action in desktopActions.values {
                switch action.work {
                case .installing?: return "安装桌面应用"
                case .upgrading?: return "更新桌面应用"
                case .opening?, .exiting?, nil: break
                }
            }
            return nil
        }()
        let pluginActivity: String? = {
            if !extensionsCatalog.installing.isEmpty { return "安装扩展" }
            if !extensionsCatalog.updating.isEmpty { return "更新扩展" }
            if !extensionsCatalog.removing.isEmpty { return "移除扩展" }
            if runtimes.contains(where: { $0.pluginBeingEdited != nil }) { return "配置扩展" }
            return nil
        }()
        let runningCount = runtimes.filter { $0.vmState != .stopped }.count
        return AppUpdateActivitySnapshot(
            accountOperation: accountOp,
            accountUpgrading: upgrading,
            baseSetupWorking: baseSetup.hasActiveWork,
            claudeCacheWorking: claudeCache.isWorking,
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
    func shutdownControl() { control?.stop(); control = nil }

    var selected: AccountRuntime? { runtimes.first { $0.id == selectedID } }
    func runtime(_ id: AccountID) -> AccountRuntime? { runtimes.first { $0.id == id } }

    func flaggedExitRecord(for ip: String?) -> FlaggedExitRecord? {
        guard let ip, let normalized = FlaggedExitStore.normalizeIP(ip) else { return nil }
        return flaggedExitRecords[normalized]
    }

    /// Other running online `fixed_node` environments sharing the exact same exit IP.
    func otherOnlineFixedRuntimesSharingExitIP(_ ip: String, excluding sourceID: AccountID) -> [AccountRuntime] {
        guard let normalized = FlaggedExitStore.normalizeIP(ip) else { return [] }
        return runtimes.filter { rt in
            rt.id != sourceID
                && rt.mode == .fixedNode
                && rt.phase == .online
                && rt.displayedProbe.flatMap { FlaggedExitStore.normalizeIP($0.ip) } == normalized
        }
    }

    /// Flags `ip` as risky. If other running online environments share the same exit IP,
    /// prompts the user to optionally pause their network together; otherwise flags immediately.
    func requestFlagExitIP(_ ip: String, reason: FlaggedExitReason, from source: AccountRuntime, note: String? = nil) {
        guard !isQuitting, let normalized = FlaggedExitStore.normalizeIP(ip) else { return }
        let affected = otherOnlineFixedRuntimesSharingExitIP(normalized, excluding: source.id)
        if affected.isEmpty {
            commitFlagExitIP(ip: normalized, reason: reason, note: note, sourceEnvName: source.config.displayName,
                             affectedIDs: [], pauseAffected: false)
        } else {
            dialog = .flagExitIP(FlagExitIPPrompt(
                ip: normalized,
                reason: reason,
                sourceEnvName: source.config.displayName,
                affectedIDs: affected.map(\.id),
                affectedNames: affected.map(\.config.displayName)
            ))
        }
    }

    @discardableResult
    func commitFlagExitIP(_ prompt: FlagExitIPPrompt, pauseAffected: Bool) -> Int {
        commitFlagExitIP(
            ip: prompt.ip,
            reason: prompt.reason,
            note: nil,
            sourceEnvName: prompt.sourceEnvName,
            affectedIDs: prompt.affectedIDs,
            pauseAffected: pauseAffected
        )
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
        guard !isQuitting else { return 0 }
        do {
            try store.ensureLayout()
            let record = try flaggedExits.flag(ip: ip, reason: reason, note: note, envName: sourceEnvName, at: date)
            flaggedExitRecords[record.ip] = record
            var pausedCount = 0
            if pauseAffected {
                for id in affectedIDs {
                    guard let rt = runtime(id),
                          rt.mode == .fixedNode,
                          rt.phase == .online,
                          rt.displayedProbe.flatMap({ FlaggedExitStore.normalizeIP($0.ip) }) == record.ip else {
                        continue
                    }
                    if rt.pauseNetworkForFlaggedExit(ip: record.ip, reason: reason) {
                        pausedCount += 1
                    }
                }
            }
            if pauseAffected, pausedCount > 0 {
                showToast("已标记出口 IP 为「\(reason.shortLabel)」，并暂停 \(pausedCount) 个同出口环境的联网")
            } else {
                showToast("已标记出口 IP 为「\(reason.shortLabel)」")
            }
            return pausedCount
        } catch {
            dialog = .error("保存出口风险标记失败：\(AccountErrorPresentation.message(error))")
            return 0
        }
    }

    func unflagExitIP(_ ip: String) {
        guard !isQuitting, let normalized = FlaggedExitStore.normalizeIP(ip) else { return }
        do {
            try store.ensureLayout()
            let removed = try flaggedExits.unflag(ip: normalized)
            flaggedExitRecords.removeValue(forKey: normalized)
            if removed {
                showToast("已清除出口 IP 风险标记")
            }
        } catch {
            dialog = .error("清除出口风险标记失败：\(AccountErrorPresentation.message(error))")
        }
    }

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
        rt.prepareUpgradePackages = { [weak self] upgrade in
            guard let setup = self?.baseSetup else { throw CancellationError() }
            return try await setup.prepareUpgradePackages(upgrade)
        }
        rt.preparationBlocksStart = { [weak self] in self?.baseBlocksAccountActions == true }
        rt.needsYieldBeforeStartVM = { [weak self] in self?.baseSetup?.needsYieldForAccountStart == true }
        rt.yieldBeforeStartVM = { [weak self] in await self?.baseSetup?.yieldForAccountStart() ?? true }
        rt.onGuestEvent = { [weak self] rt, e in self?.guestEvent(rt, e) }
        rt.terminal.onClipboardWrite = { [weak self, weak rt] changeCount in
            guard let self, let rt else { return }
            self.recordTerminalClipboardCopy(for: rt, changeCount: changeCount)
        }
        rt.onBindingRetryConfigChanged = { [weak self] in
            self?.showToast("环境设置已变化，请重新绑定网络，或将此环境关机后再启动。", duration: 6)
        }
        rt.desktopApps.onOAuth = { [weak self, weak rt] stage in
            guard let self, let rt, self.selected === rt, self.visibleTabs.contains(.application),
                  self.sheet == nil, self.dialog == nil, self.oauthPending != rt.id,
                  rt.lifecycleRefusal == nil, rt.vmState != .stopping,
                  self.tab == .browser || self.tab == .application else { return }
            if stage == .browserOpened { self.desktopLaunchNavigation = nil }
            self.programmaticFocus(rt)
            self.setTab(stage == .browserOpened ? .browser : .application, byUser: false, focusGuest: false)
        }
        rt.desktopApps.onExitInvalidated = { [weak self, weak rt] stillUnverified in
            guard let self, let rt else { return }
            let key = ObjectIdentifier(rt)
            guard let action = self.desktopActions[key], action.work == .exiting ||
                    action.failure == .exit || action.failure == .stopUnverified else { return }
            self.desktopActions[key] = stillUnverified ? .init(failure: .stopUnverified) : nil
        }
        rt.desktopApps.onFocus = { [weak self, weak rt] focus in
            guard let self, let rt, self.selected === rt else { return }
            self.followDesktopFocus(focus, in: rt)
        }
        let updates = rt.objectWillChange.sink { [weak self, weak rt] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.selected === rt { self.reconcileWorkspaceTabs() }
                self.anyChange.send()
                self.baseSetup?.notifyResourceAvailabilityChanged()
            }
        }
        // The runtime reports this terminal gateway error once. A later folder or clipboard
        // error can replace lastError, but only ending the VM clears its gateway failure.
        let gateway = rt.$lastError.dropFirst().sink { [weak self, weak rt] error in
            guard error == AccountRuntime.gatewayFlushFailure, let rt,
                  rt.vmState == .starting || rt.vmState == .running else { return }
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
        desktopFocusRequest?.cancel()
        desktopLaunchNavigation = nil
        imeVisible = false
        if tab != .overview, selected?.lifecycleRefusal != nil { tab = .overview }
        reconcileWorkspaceTabs()
        if let rt = selected { focusDesktopWorkspace(visibleTab, in: rt) }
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
        !isQuitting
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
        } else if baseAvailable, RuntimeFreshness.canAutoUpgrade(installed: baseInfo, to: baseSetup.manifest) {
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
        let tabs = visibleTabs
        if tabs != lastWorkspaceTabs {
            selected?.vmView?.invalidateShortcutRouting()
            lastWorkspaceTabs = tabs
        }
        if !tabs.contains(tab) || (tab == .application && (selected?.isResetting == true || selected?.vmState == .stopping)) {
            tab = .overview
        }
        if selected?.lifecycleRefusal != nil { desktopFocusRequest?.cancel() }
        AppDelegate.shared?.updateWorkspaceMenu()
    }

    /// Browser/terminal on a stopped account boots it first (design: 正在启动 …).
    /// `byUser: false` for app-initiated switches (they must not count as a clipboard gesture).
    func setTab(_ t: Tab, byUser: Bool = true, focusGuest: Bool = true) {
        guard !isQuitting, visibleTabs.contains(t) else { return }
        if t == .application, !canSelectWorkspaceTab(t) { return }
        if t != .overview, let rt = selected, !lifecycleAllowed(rt) { return }
        if byUser { desktopLaunchNavigation = nil }
        tab = t
        imeVisible = false
        guard let rt = selected else { return }
        if byUser { noteUserGesture(rt) }
        // A pending fixed node would only be refused: its page asks for the node instead (绑定节点).
        if t == .browser || t == .terminal {
            if rt.vmState == .stopped, rt.lifecycleRefusal == nil, !NodeWizard.needsBinding(rt) {
                rt.start { [weak self, weak rt] result in
                    guard let self, let rt, !isQuitting, runtime(rt.id) === rt else { return }
                    if case .failure(let error) = result,
                       rt.lastError == nil, rt.guestStartupError == nil, rt.vmState == .stopped {
                        showToast(UserErrorFormatter.message(error))
                    }
                }
            }
        }
        if t == .terminal, rt.vmState == .running { rt.terminal.ensureOpen(cwd: rt.terminal.cwd ?? Self.defaultTerminalCwd(rt.config, isSamePathMounted: rt.isSamePathMounted)) }
        if t == .browser, let v = rt.vmView {
            DispatchQueue.main.async { [weak self] in
                guard self?.selected === rt, self?.visibleTab == .browser else { return }
                v.window?.makeFirstResponder(v)
            }
        }
        if focusGuest { focusDesktopWorkspace(t, in: rt) }
    }

    private func focusDesktopWorkspace(_ target: Tab, in rt: AccountRuntime) {
        desktopFocusRequest?.cancel()
        guard (target == .browser || target == .application), rt.vmState == .running,
              rt.desktopAppProjection.guest != nil else { return }
        let request = DesktopFocusRequest()
        desktopFocusRequest = request
        Task { [weak self, weak rt] in
            defer {
                request.cancel()
                if self?.desktopFocusRequest === request { self?.desktopFocusRequest = nil }
            }
            guard let self, let rt, request.isCurrent, selected === rt, visibleTab == target else { return }
            let current: @Sendable () -> Bool = { request.isCurrent }
            if target == .browser { try? await rt.desktopApps.activateBrowser(while: current) }
            else { try? await rt.desktopApps.focusApp(while: current) }
        }
    }

    private func followDesktopFocus(_ focus: DesktopGuest.Focus, in rt: AccountRuntime) {
        guard desktopFocusRequest == nil, visibleTabs.contains(.application), sheet == nil, oauthPending != rt.id,
              rt.lifecycleRefusal == nil, tab == .application || tab == .browser else { return }
        let target: Tab
        switch focus {
        case .browser: target = .browser
        case .app: target = .application
        case .none: return
        }
        guard target != tab else { return }
        programmaticFocus(rt)
        setTab(target, byUser: false, focusGuest: false)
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

    // MARK: desktop apps

    func desktopPresentation(for rt: AccountRuntime) -> AccountDesktopApps.Presentation {
        #if DEBUG
        if let fixture = desktopPreview, fixture.account == rt.id { return fixture.presentation }
        #endif
        return rt.desktopApps.presentation
    }

    var desktopHostVersion: () -> String = { ExtensionsCatalog.appVersion }

    private func desktopSelection(forDiskID diskID: String?) -> DesktopArtifactStore.Selection? {
        let catalog = store.desktopCatalog
        guard let index = catalog.index, Date() < index.expires, let disk = diskID,
              let selection = try? catalog.artifacts.selection(index: index, baseDiskID: disk, hostVersion: desktopHostVersion()),
              catalog.revocations?.contains(where: { $0.matches(id: selection.app.id, version: selection.app.version) }) == false
        else { return nil }
        return selection
    }

    private func desktopSelection(for rt: AccountRuntime) -> DesktopArtifactStore.Selection? {
        desktopSelection(forDiskID: rt.config.desktopDiskID)
    }

    /// Whether the overview「扩展」card should display the desktop app row for `rt`.
    /// Host-only cache without any account-level record or active operation stays hidden on overview,
    /// while `desktopRow(for:)` keeps projecting the full row for first-install flows from「扩展管理…」.
    func desktopRowVisible(for rt: AccountRuntime) -> Bool {
        let presentation = desktopPresentation(for: rt)
        let entry = rt.desktopAppProjection.guest?.entry
        let diskMismatch = presentation.diskMismatch
        let recordUnreadable = presentation.recordUnreadable || (!diskMismatch && entry?.install == .unknown)
        let key = ObjectIdentifier(rt)
        return presentation.installed != nil
            || presentation.knownActiveVersion != nil
            || presentation.pending != nil
            || diskMismatch
            || recordUnreadable
            || desktopActions[key] != nil
            || desktopCapacity[key] != nil
            || desktopReinstallAccounts.contains(rt.id)
    }

    func desktopRow(for rt: AccountRuntime) -> (name: String, spec: DesktopAppRowSpec)? {
        #if DEBUG
        if let fixture = desktopPreview, fixture.account == rt.id { return (DesktopAppUX.name, fixture.row) }
        #endif
        let catalog = store.desktopCatalog
        let cached = catalog.library?.entries.first
        let listed = catalog.index?.apps.first
        let presentation = desktopPresentation(for: rt)
        let projection = rt.desktopAppProjection
        let installed = presentation.installed
        let guest = projection.guest
        let entry = guest?.entry
        let diskMismatch = presentation.diskMismatch
        let recordUnreadable = presentation.recordUnreadable || (!diskMismatch && entry?.install == .unknown)
        guard cached != nil || installed != nil || presentation.knownActiveVersion != nil ||
              presentation.pending != nil || diskMismatch || recordUnreadable
        else { return nil }
        let selection = desktopSelection(for: rt)
        let active = presentation.knownActiveVersion != nil
        let accountKey = ObjectIdentifier(rt)
        let action = desktopActions[accountKey]
        let version = installed?.version ?? presentation.knownActiveVersion
        let update = version.flatMap(DebianVersion.init).flatMap { version in
            selection.flatMap { DebianVersion($0.app.version) }.map { version < $0 }
        } ?? false
        let pending = presentation.pending
        var facts = DesktopAppRowSpec.Facts()
        facts.reconnect = rt.desktopApps.handshakeFailed && rt.allowsDesktopControl &&
            rt.guest.isConnected && !presentation.legacy && !diskMismatch && rt.operation == nil
        facts.installed = installed != nil
        facts.knownActive = active
        facts.hasWindow = entry?.hasWindow == true
        facts.canExit = presentation.canExit
        facts.removing = cached?.state == .removing || pending == .uninstall
        facts.work = action?.work
        facts.progressText = action?.progressText
        facts.failure = action?.failure
        if facts.work == nil, facts.failure == nil, let space = desktopCapacity[accountKey] {
            facts.failure = .space(space.rowFailure)
        }
        if entry?.run == .stopping { facts.work = .exiting }
        if facts.work == nil, entry?.run == .starting { facts.work = .opening }
        if active, facts.failure == nil, entry?.code == .stopUnverified { facts.failure = .stopUnverified }
        if facts.failure == nil, entry?.run == .failed { facts.failure = active ? .exit : .open }
        if pending == .install || pending == .upgrade {
            let upgrading = pending == .upgrade
            if projection.job?.state == .failed || projection.job?.state == .unknown || entry?.install == .incomplete {
                if facts.failure == nil { facts.failure = upgrading ? .upgrade : .install }
            } else if presentation.hasControl {
                facts.work = upgrading ? .upgrading : .installing
            }
        }
        facts.libraryUnreadable = catalog.library == nil || catalog.revocations == nil
        facts.diskMismatch = diskMismatch
        facts.recordUnreadable = recordUnreadable
        facts.revoked = version.map { version in
            catalog.lastVerifiedRevocations.contains { $0.matches(id: DesktopGuest.appID, version: version) }
        } ?? false
        if rt.operation?.kind == .exportBackup { facts.operation = "正在导出备份" }
        else if rt.operation?.kind != .desktopApps { facts.operation = rt.lifecycleRefusal }
        if rt.vmState == .stopping { facts.operation = "正在关机…" }
        else if rt.vmState == .stopped, facts.operation == nil, !NodeWizard.needsBinding(rt),
                let refusal = rt.powerControl.startRefusal {
            facts.operation = refusal
        }
        let upgradeManifest = rt.upgradeManifest()
        let canAutoUpgrade = rt.canAutoUpgradeSystem
        let targetUpgradeSelection = canAutoUpgrade ? desktopSelection(forDiskID: upgradeManifest?.diskID) : nil
        let oneClickUpgradeInstall = installed == nil && !active && canAutoUpgrade && targetUpgradeSelection != nil
        let baseBackgroundStatus: String? = {
            guard let manifest = baseSetup.manifest,
                  baseInfo?.diskID != manifest.diskID,
                  rt.config.desktopDiskID != manifest.diskID,
                  RuntimeFreshness.canAutoUpgrade(installed: baseInfo, to: manifest) else { return nil }
            switch baseSetup.backgroundPhase {
            case .downloading, .waitingForIdle, .provisioning, .retryScheduled:
                return DesktopAppUX.baseUpdating
            case .idle:
                return baseSetup.downloadPaused ? nil : DesktopAppUX.baseUpdating
            case .pausedInsufficientDiskSpace(let required, let available):
                return DesktopAppUX.baseUpdateInsufficientSpace(required: required, available: available)
            case .failed:
                return DesktopAppUX.baseUpdateFailed
            }
        }()
        let legacyStatus: String = {
            if canAutoUpgrade {
                return rt.vmState == .running ? DesktopAppUX.autoUpgradeRunning : DesktopAppUX.autoUpgradeStopped
            }
            switch rt.systemUpgradeSkip {
            case .modified:
                return DesktopAppUX.upgradeSkippedModified
            case .failed:
                return DesktopAppUX.upgradeSkippedFailed
            case nil:
                break
            }
            if let baseBackgroundStatus {
                return baseBackgroundStatus
            }
            return DesktopAppUX.legacy
        }()
        let unalignedLegacyDisk: Bool = {
            guard installed == nil, selection == nil, !active,
                  catalog.indexReadError != .expired,
                  let index = catalog.index, Date() < index.expires,
                  let app = index.apps.first, app.supports(hostVersion: desktopHostVersion()) else {
                return false
            }
            if let currentDisk = rt.config.desktopDiskID,
               app.variants.contains(where: { $0.baseDiskID == currentDisk }) {
                return false
            }
            if let target = upgradeManifest?.diskID,
               canAutoUpgrade || rt.systemUpgradeSkip != nil,
               app.variants.contains(where: { $0.baseDiskID == target }),
               rt.config.desktopDiskID != target {
                return true
            }
            if baseBackgroundStatus != nil, let target = baseSetup.manifest?.diskID,
               app.variants.contains(where: { $0.baseDiskID == target }),
               rt.config.desktopDiskID != target {
                return true
            }
            if let disk = baseInfo?.diskID,
               app.variants.contains(where: { $0.baseDiskID == disk }),
               rt.config.desktopDiskID != disk {
                return true
            }
            return false
        }()
        let isLegacyEnvironment = guest?.session == .legacy || presentation.legacy ||
            (rt.vmState == .running && unalignedLegacyDisk)
        let vmNeedsMemoryUpgrade = rt.vmState == .running &&
            (projection.admission == .memoryRequired || rt.needsRestartForDesktopResources)
        let needsRestartForMode = rt.vmState == .running && rt.bootedMode == .offline && rt.mode != .offline
        let oneClickRestartableFirstInstall = installed == nil && !active && !isLegacyEnvironment && selection != nil &&
            (vmNeedsMemoryUpgrade || projection.admission == .restartRequired || needsRestartForMode)
        facts.restartRequired = projection.admission == .restartRequired &&
            !oneClickUpgradeInstall && !oneClickRestartableFirstInstall && !(installed == nil && isLegacyEnvironment)
        if vmNeedsMemoryUpgrade, installed != nil {
            facts.restartRequired = true
        }
        if needsRestartForMode, !oneClickUpgradeInstall, !oneClickRestartableFirstInstall {
            facts.restartRequired = true
        }
        if NodeWizard.needsBinding(rt) || rt.mode == .offline { facts.network = DesktopAppUX.binding }
        else if rt.pluginNetworkPaused { facts.network = AccountPhase.pausedDisconnected.label }
        else if rt.vmState == .running, !rt.desktopNetworkReady, !needsRestartForMode { facts.network = "正在连接…" }
        facts.upgradeModifiedPaths = rt.upgradeModifiedPaths
        if !oneClickUpgradeInstall {
            if isLegacyEnvironment { facts.environment = legacyStatus }
            else if guest?.session == .keyringUnavailable { facts.environment = "登录钥匙环不可用" }
            else if guest?.resource == .unverified || guest?.session == .unverified || guest?.device == .unverified {
                facts.environment = "应用暂不可用"
            } else if guest?.resource == .insufficientMemory, !vmNeedsMemoryUpgrade { facts.memoryRequired = true }
        }
        if rt.isUpgrading, action?.work == nil {
            facts.waiting = "正在更新系统组件…"
        } else if !oneClickUpgradeInstall, !oneClickRestartableFirstInstall {
            if rt.vmState == .running, !presentation.hasControl { facts.waiting = "正在连接…" }
            else if (rt.vmState == .starting || (rt.vmState == .running && projection.admission == .unavailable)),
                    action?.work == nil { facts.waiting = "正在准备…" }
        } else if rt.vmState == .starting, action?.work == nil {
            facts.waiting = "正在准备…"
        }
        if selection == nil, !active, !oneClickUpgradeInstall {
            if catalog.refreshing, installed == nil {
                facts.recheckingCatalog = true
            } else if catalog.indexReadError == .expired || catalog.index.map({ Date() >= $0.expires }) == true {
                facts.authorization = "应用列表已过期"
            } else if catalog.index == nil { facts.authorization = "暂时无法验证应用列表" }
            else if catalog.index?.apps.isEmpty == true { facts.authorization = "已下架" }
            else if installed == nil, let app = catalog.index?.apps.first {
                if !app.supports(hostVersion: desktopHostVersion()) {
                    facts.authorization = ExtensionsSheetSpec.updateRequired
                } else if unalignedLegacyDisk {
                    facts.authorization = legacyStatus
                } else {
                    facts.authorization = DesktopAppUX.unsupported
                }
            }
        }
        facts.upgradeInstall = oneClickUpgradeInstall
        facts.update = update
        facts.stopped = rt.vmState == .stopped
        facts.reinstall = desktopReinstallAccounts.contains(rt.id)
        return (cached?.name ?? listed?.name ?? DesktopAppUX.name, .derive(facts))
    }

    func recheckDesktopCatalog(for rt: AccountRuntime) {
        guard !isQuitting else { return }
        var targets = Set(extensionsCatalog.applications.accountDiskIDs)
        if let disk = rt.config.desktopDiskID { targets.insert(disk) }
        if let upgradeDisk = rt.upgradeManifest()?.diskID { targets.insert(upgradeDisk) }
        _ = extensionsCatalog.applications.scheduleBackgroundRefresh(forDiskIDs: targets, force: true)
    }

    func retryAccountUpgrade(for rt: AccountRuntime) {
        guard !isQuitting, runtime(rt.id) === rt else { return }
        if selected === rt, sheet == nil, dialog == nil,
           rt.isUpgradeEligibleIgnoringSkip,
           desktopPresentation(for: rt).installed == nil,
           !NodeWizard.needsBinding(rt), rt.mode != .offline, rt.lifecycleRefusal == nil,
           rt.vmState == .running || (rt.vmState == .stopped && rt.powerControl.startRefusal == nil),
           let selection = desktopSelection(forDiskID: rt.upgradeManifest()?.diskID) {
            let name = desktopRow(for: rt)?.name ?? DesktopAppUX.name
            let needsRestartForMemory = rt.needsRestartForDesktopResources
            let needsRestartForOther = rt.vmState == .running &&
                (rt.desktopAppProjection.admission == .restartRequired || (rt.bootedMode == .offline && rt.mode != .offline))
            dialog = .desktopOpen(.init(runtime: rt, name: name, selection: selection,
                                        kind: .firstInstall, currentVersion: nil, allowCurrent: false,
                                        needsRestartForMemory: needsRestartForMemory,
                                        needsSystemUpgrade: true,
                                        needsRestartForOther: needsRestartForOther,
                                        clearsUpgradeSkip: true,
                                        sourceVM: rt.vmState == .running ? rt.readyVM : nil))
            return
        }
        rt.clearUpgradeSkipForRetry()
        if rt.vmState == .running {
            restart(rt)
        } else if rt.vmState == .stopped {
            powerToggle(rt)
        }
    }

    func revealUpgradeLog(for rt: AccountRuntime) {
        let logFile = rt.paths.logsDir(rt.id).appendingPathComponent("upgrade.log")
        if FileManager.default.fileExists(atPath: logFile.path) {
            NSWorkspace.shared.activateFileViewerSelecting([logFile])
        } else if FileManager.default.fileExists(atPath: rt.paths.logsDir(rt.id).path) {
            NSWorkspace.shared.open(rt.paths.logsDir(rt.id))
        } else {
            exportDiagnostics()
        }
    }

    struct DesktopFirstInstallTarget {
        let name: String
        let selection: DesktopArtifactStore.Selection
        let needsSystemUpgrade: Bool
    }

    /// Read-only precondition check shared by `requestDesktopOpen` and `DesktopExtensionsCatalog.handoffFirstInstall`.
    /// Does not check `sheet == nil` so the extensions sheet can validate before closing itself.
    func desktopFirstInstallTarget(for rt: AccountRuntime) -> DesktopFirstInstallTarget? {
        guard selected === rt, dialog == nil, !isQuitting,
              let row = desktopRow(for: rt), row.spec.open == .firstInstall else { return nil }
        if rt.vmState != .running {
            guard rt.vmState == .stopped, rt.powerControl.startRefusal == nil else { return nil }
        }
        let needsSystemUpgrade = rt.canAutoUpgradeSystem && desktopSelection(for: rt) == nil
        let selection = needsSystemUpgrade
            ? desktopSelection(forDiskID: rt.upgradeManifest()?.diskID)
            : desktopSelection(for: rt)
        guard let selection else { return nil }
        return DesktopFirstInstallTarget(name: row.name, selection: selection, needsSystemUpgrade: needsSystemUpgrade)
    }

    func requestDesktopOpen(_ rt: AccountRuntime) {
        guard selected === rt, sheet == nil, dialog == nil, !isQuitting,
              let row = desktopRow(for: rt) else { return }
        if rt.vmState != .running {
            guard rt.vmState == .stopped, rt.powerControl.startRefusal == nil else { return }
        }
        switch row.spec.open {
        case .disabled, .progress: break
        case .reconnect:
            let key = ObjectIdentifier(rt)
            if desktopActions[key]?.work == .opening { desktopActions[key] = nil }
            rt.desktopApps.retryHandshake()
        case .current: openDesktop(rt, replacing: nil)
        case .firstInstall:
            guard let target = desktopFirstInstallTarget(for: rt) else { return }
            let version = desktopPresentation(for: rt).installed?.version
            let allowCurrent = version.map { version in
                store.desktopCatalog.revocations?.contains { $0.matches(id: DesktopGuest.appID, version: version) } == false
            } ?? false
            let needsRestartForMemory = rt.needsRestartForDesktopResources
            let needsRestartForOther = rt.vmState == .running &&
                (rt.desktopAppProjection.admission == .restartRequired || (rt.bootedMode == .offline && rt.mode != .offline))
            dialog = .desktopOpen(.init(runtime: rt, name: target.name, selection: target.selection,
                                        kind: .firstInstall, currentVersion: version, allowCurrent: allowCurrent,
                                        needsRestartForMemory: needsRestartForMemory,
                                        needsSystemUpgrade: target.needsSystemUpgrade,
                                        needsRestartForOther: needsRestartForOther,
                                        sourceVM: rt.vmState == .running ? rt.readyVM : nil))
        case .chooseUpdate:
            guard let selection = desktopSelection(for: rt) else { return }
            let version = desktopPresentation(for: rt).installed?.version
            let allowCurrent = version.map { version in
                store.desktopCatalog.revocations?.contains { $0.matches(id: DesktopGuest.appID, version: version) } == false
            } ?? false
            dialog = .desktopOpen(.init(runtime: rt, name: row.name, selection: selection,
                                        kind: .chooseUpdate, currentVersion: version, allowCurrent: allowCurrent,
                                        needsRestartForMemory: false,
                                        needsSystemUpgrade: false,
                                        needsRestartForOther: false,
                                        sourceVM: rt.vmState == .running ? rt.readyVM : nil))
        }
    }

    func acceptDesktopOpen(_ prompt: DesktopOpenPrompt, install: Bool) {
        let rt = prompt.runtime
        let row = desktopRow(for: rt)
        let rowMatches = prompt.clearsUpgradeSkip ? row?.spec.remedy == .retryUpgrade : row?.spec.open == prompt.kind
        guard selected === rt, sheet == nil, !isQuitting,
              rt.vmState == .running || (rt.vmState == .stopped && rt.powerControl.startRefusal == nil),
              desktopPresentation(for: rt).installed?.version == prompt.currentVersion,
              rowMatches else { return }
        if install {
            if prompt.needsSystemUpgrade {
                let upgradeEligible = prompt.clearsUpgradeSkip ? rt.isUpgradeEligibleIgnoringSkip : rt.canAutoUpgradeSystem
                guard upgradeEligible,
                      desktopSelection(forDiskID: rt.upgradeManifest()?.diskID) == prompt.selection else {
                    showToast("应用列表已更新")
                    return
                }
            } else {
                guard desktopSelection(for: rt) == prompt.selection else { showToast("应用列表已更新"); return }
            }
            if prompt.needsRestart {
                guard rt.vmState == .running, rt.readyVM == prompt.sourceVM else {
                    showToast("环境状态已变化，请重试")
                    return
                }
            }
            if prompt.clearsUpgradeSkip {
                rt.clearUpgradeSkipForRetry()
            }
            openDesktop(rt, replacing: prompt.selection, restartForDesktop: prompt.needsRestart,
                        expectSystemUpgrade: prompt.needsSystemUpgrade)
        } else {
            guard let version = desktopPresentation(for: rt).installed?.version,
                  store.desktopCatalog.revocations?.contains(where: { $0.matches(id: DesktopGuest.appID, version: version) }) == false
            else { return }
            openDesktop(rt, replacing: nil)
        }
    }

    func waitForDesktopOpen(_ rt: AccountRuntime, vm: UUID, action: UUID, until deadline: ContinuousClock.Instant,
                            sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async -> Void) async throws {
        let key = ObjectIdentifier(rt)
        func ready() throws -> Bool {
            try Task.checkCancellation()
            guard runtime(rt.id) === rt, rt.readyVM == vm, rt.allowsDesktopControl,
                  desktopActions[key]?.id == action, !rt.desktopApps.handshakeFailed,
                  rt.lifecycleRefusal == nil, ContinuousClock.now < deadline
            else { throw DesktopGuest.Code.notAllowed }
            let projection = rt.desktopAppProjection
            switch projection.admission {
            case .available, .revoked, .memoryRequired, .restartRequired: return true
            default: return rt.desktopApps.legacy || projection.guest?.session == .keyringUnavailable
            }
        }

        // No suspension between the first check and subscription on MainActor. Only
        // re-read state in the consumer, after @Published setters have committed.
        if try ready() { return }
        let (signals, listener) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var invalidated = false
        func invalidate() {
            // finish() alone cannot withdraw a wake already delivered to the consumer.
            invalidated = true
            listener.finish()
        }
        let subscriptions = [
            rt.$desktopAppProjection.removeDuplicates {
                $0.admission == $1.admission && $0.guest?.session == $1.guest?.session
            }.dropFirst().sink { _ in listener.yield() },
            // confirmGuestPing also sets guestBuild when only capabilities change.
            rt.$guestBuild.dropFirst().sink { _ in listener.yield() },
            rt.$vmState.sink { if $0 != .running { invalidate() } },
            rt.$operation.sink { if $0 != nil { invalidate() } },
            $desktopActions.sink { if $0[key]?.id != action { invalidate() } },
            $runtimes.sink { if !$0.contains(where: { $0 === rt }) { invalidate() } },
            // Handshake failure sends a manual notification from didSet.
            rt.objectWillChange.sink { _ in
                if rt.desktopApps.handshakeFailed || !rt.allowsDesktopControl { invalidate() }
            }
        ]
        let timer = Task {
            await sleepUntil(deadline)
            invalidate()
        }
        defer {
            timer.cancel()
            subscriptions.forEach { $0.cancel() }
            listener.finish()
        }
        for await _ in signals {
            if invalidated { break }
            if try ready() { return }
        }
        try Task.checkCancellation()
        throw DesktopGuest.Code.notAllowed
    }

    func openDesktop(_ rt: AccountRuntime, replacing selection: DesktopArtifactStore.Selection?,
                     restartForDesktop: Bool = false,
                     expectSystemUpgrade: Bool = false,
                     sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async -> Void = {
                         try? await Task.sleep(until: $0, clock: .continuous)
                     }) {
        guard runtime(rt.id) === rt, rt.lifecycleRefusal == nil,
              rt.vmState == .running || rt.vmState == .stopped else { return }
        let key = ObjectIdentifier(rt)
        guard desktopActions[key]?.work == nil else { return }
        let wasInstalled = desktopPresentation(for: rt).installed != nil
        let willInstall = selection != nil || expectSystemUpgrade
        let navigation = UUID()
        desktopLaunchNavigation = navigation
        let initialWork: DesktopAppRowSpec.Work = willInstall ? (wasInstalled ? .upgrading : .installing) : .opening
        let initialProgress: String? = if expectSystemUpgrade { "正在更新系统组件…" }
            else if restartForDesktop { "正在重启环境…" }
            else if willInstall && rt.vmState == .stopped { "正在启动环境…" }
            else { nil }
        let needsStartOrRestart = restartForDesktop || rt.vmState == .stopped
        let action = DesktopAppAction(work: initialWork, progressText: initialProgress, awaitingRestart: needsStartOrRestart)
        desktopActions[key] = action
        Task { [weak self, weak rt] in
            guard let self, let rt, runtime(rt.id) === rt, desktopActions[key]?.id == action.id else { return }
            var packageFailure: DesktopAppRowSpec.Failure? = willInstall ? (wasInstalled ? .upgrade : .install) : nil
            do {
                if restartForDesktop {
                    guard rt.vmState == .running, let originalVM = rt.readyVM else {
                        throw DesktopGuest.Code.notAllowed
                    }
                    let originalDisk = try? DesktopDiskIdentity(disk: rt.paths.disk(rt.id))
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        let label = expectSystemUpgrade ? "正在更新系统组件…" : "正在重启 \(rt.config.displayName)…"
                        var resumed = false
                        func finish(_ result: Result<Void, Error>) {
                            guard !resumed else { return }
                            resumed = true
                            continuation.resume(with: result)
                        }
                        let accepted = rt.runStoppedOperation(.restart, onFailure: { error in
                            finish(.failure(error))
                        }) { [weak self, weak rt] _ in
                            guard let self, let rt else { finish(.failure(CancellationError())); return }
                            guard !self.isQuitting, self.runtime(rt.id) === rt,
                                  self.desktopActions[key]?.id == action.id else {
                                finish(.failure(CancellationError()))
                                return
                            }
                            if let originalDisk, (try? DesktopDiskIdentity(disk: rt.paths.disk(rt.id))) != originalDisk {
                                finish(.failure(DesktopAppError.corruptState))
                                return
                            }
                            rt.start(bootText: label, bootPurpose: .desktopApp) { result in
                                finish(result)
                            }
                        }
                        if !accepted {
                            finish(.failure(DesktopAppError.busy))
                        } else if rt.operation?.kind == .restart, rt.vmState == .stopping {
                            rt.bootText = label
                        }
                    }
                    if desktopActions[key]?.id == action.id {
                        desktopActions[key]?.awaitingRestart = false
                    }
                    guard !Task.isCancelled, !isQuitting, runtime(rt.id) === rt,
                          desktopActions[key]?.id == action.id,
                          let restartedVM = rt.readyVM, restartedVM != originalVM
                    else { throw DesktopGuest.Code.notAllowed }
                } else if rt.vmState == .stopped {
                    let bootLabel = expectSystemUpgrade ? "正在更新系统组件…" : nil
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        rt.start(bootText: bootLabel, bootPurpose: .desktopApp) { continuation.resume(with: $0) }
                    }
                    if desktopActions[key]?.id == action.id {
                        desktopActions[key]?.awaitingRestart = false
                    }
                }
                if expectSystemUpgrade {
                    if rt.systemUpgradeSkip != nil {
                        if desktopActions[key]?.id == action.id { desktopActions[key] = nil }
                        return
                    }
                    if let target = rt.upgradeManifest()?.diskID, rt.config.needsSystemUpgrade(to: target) {
                        throw DesktopAppError.unavailable
                    }
                }
                guard let vm = rt.readyVM else { throw DesktopGuest.Code.notAllowed }
                if willInstall, desktopActions[key]?.id == action.id {
                    desktopActions[key]?.progressText = "正在准备安装环境…"
                }
                let deadline = ContinuousClock.now.advanced(by: .seconds(20))
                try await waitForDesktopOpen(rt, vm: vm, action: action.id, until: deadline, sleepUntil: sleepUntil)
                guard !Task.isCancelled, runtime(rt.id) === rt, rt.readyVM == vm,
                      desktopActions[key]?.id == action.id, rt.desktopApps.hasControl,
                      !rt.desktopApps.handshakeFailed, rt.lifecycleRefusal == nil,
                      ContinuousClock.now < deadline
                else { throw DesktopGuest.Code.notAllowed }
                if willInstall {
                    desktopActions[key]?.work = wasInstalled ? .upgrading : .installing
                    desktopActions[key]?.progressText = "正在检查版本…"
                    await store.desktopCatalog.refreshBeforeOpen(forDiskID: rt.config.desktopDiskID)
                    guard !Task.isCancelled, desktopActions[key]?.id == action.id, rt.readyVM == vm else { return }
                    let resolvedSelection = desktopSelection(for: rt)
                    guard let installSelection = resolvedSelection else {
                        if store.desktopCatalog.indexReadError == .expired ||
                            store.desktopCatalog.index.map({ Date() >= $0.expires }) == true {
                            throw DesktopAppError.expired
                        }
                        throw DesktopAppError.unavailable
                    }
                    if !expectSystemUpgrade, let expected = selection, wasInstalled, installSelection != expected {
                        throw DesktopAppError.authorizationChanged
                    }
                    desktopActions[key]?.progressText = "正在下载…"
                    try await rt.desktopApps.install(installSelection, onProgress: { [weak self] progress in
                        guard let self, let current = self.desktopActions[key],
                              current.id == action.id,
                              current.work == .installing || current.work == .upgrading else { return }
                        self.desktopActions[key]?.progressText = DesktopAppUX.downloadProgressText(progress)
                    }, onInstalling: { [weak self] in
                        guard let self, self.desktopActions[key]?.id == action.id else { return }
                        self.desktopActions[key]?.progressText = nil
                    })
                    guard desktopActions[key]?.id == action.id, rt.readyVM == vm else { return }
                    packageFailure = nil
                    desktopCapacity[key] = nil
                    desktopReinstallAccounts.remove(rt.id)
                    desktopActions[key]?.work = .opening
                    desktopActions[key]?.progressText = nil
                }
                if rt.desktopAppProjection.installed?.hasWindow == true {
                    do { try await rt.desktopApps.activateApp() }
                    catch DesktopGuest.Code.noWindow {
                        guard desktopActions[key]?.id == action.id, rt.readyVM == vm else { return }
                        try await rt.desktopApps.open()
                    }
                } else { try await rt.desktopApps.open() }
                guard desktopActions[key]?.id == action.id, rt.readyVM == vm else { return }
                desktopActions[key] = nil
                if selected === rt, desktopLaunchNavigation == navigation, oauthPending != rt.id,
                   visibleTabs.contains(.application) {
                    programmaticFocus(rt)
                    setTab(.application, byUser: false, focusGuest: false)
                }
            } catch {
                guard desktopActions[key]?.id == action.id else { return }
                desktopActions[key]?.awaitingRestart = false
                if expectSystemUpgrade, rt.systemUpgradeSkip != nil {
                    desktopActions[key] = nil
                    return
                }
                if error is CancellationError {
                    desktopActions[key] = nil
                    return
                }
                if let resourceError = error as? VMResourceError {
                    desktopActions[key] = nil
                    dialog = .error("启动失败：\(resourceError)")
                    return
                }
                if rt.desktopApps.handshakeFailed {
                    desktopActions[key] = nil
                    return
                }
                if let space = error as? DesktopSpaceFailure {
                    desktopCapacity[key] = space
                    desktopActions[key] = nil
                    return
                }
                if error as? DesktopAppError == .insufficientSpace {
                    desktopCapacity[key] = .checkFailed(target: .host(.accountDisk, requiredBytes: DesktopSpaceBudget.minimumBytes))
                    desktopActions[key] = nil
                    return
                }
                desktopActions[key] = .init(failure: packageFailure ?? .open)
            }
        }
    }

    func exitDesktop(_ rt: AccountRuntime) {
        guard selected === rt, desktopRow(for: rt)?.spec.exit == .available,
              let target = rt.desktopApps.exitTarget else { return }
        let key = ObjectIdentifier(rt)
        let action = DesktopAppAction(work: .exiting)
        desktopActions[key] = action
        Task { [weak self, weak rt] in
            guard let self, let rt, desktopActions[key]?.id == action.id else { return }
            do {
                try await rt.desktopApps.exit(target)
                if desktopActions[key]?.id == action.id { desktopActions[key] = nil }
            } catch {
                guard desktopActions[key]?.id == action.id else { return }
                let unknown = (error as? DesktopGuest.Code) == .stopUnverified ||
                    (error as? DesktopAppError) == .stopUnverified || !rt.desktopApps.hasControl
                desktopActions[key] = .init(failure: unknown ? .stopUnverified : .exit)
            }
        }
    }

    func markDesktopReinstall(_ id: AccountID) {
        desktopReinstallAccounts.insert(id)
    }

    func performDesktopRemedy(_ remedy: DesktopAppRowSpec.Remedy, for rt: AccountRuntime) {
        switch remedy {
        case .bind: presentGlobalSheet(.replaceNode(rt))
        case .start: powerToggle(rt)
        case .restart: restart(rt)
        case .shutdown: shutdown(rt)
        case .exportBackup: presentGlobalSheet(.exportBackup(rt))
        case .reload: store.desktopCatalog.reload()
        case .retryBase: retryBackgroundBaseUpdate()
        case .recheckCatalog: recheckDesktopCatalog(for: rt)
        case .retryUpgrade: retryAccountUpgrade(for: rt)
        case .openBrowser: setTab(.browser)
        case .revealUpgradeLog: revealUpgradeLog(for: rt)
        case .catalog: presentGlobalSheet(.extensions)
        case .checkUpdate:
            if updater.availability.isAvailable {
                checkForAppUpdates()
            } else if presentGlobalSheet(.preferences) {
                checkForAppUpdates()
            }
        }
    }

    func capacityWarning(for rt: AccountRuntime) -> DesktopSpaceFailure? {
        desktopCapacity[ObjectIdentifier(rt)]
    }

    func recheckDesktopCapacity(_ rt: AccountRuntime, warning: DesktopSpaceFailure,
                                retryDelay: Duration = .seconds(5)) async {
        let key = ObjectIdentifier(rt)
        while !Task.isCancelled, selected === rt, desktopCapacity[key] == warning {
            do {
                try await rt.desktopApps.recheckCapacity(warning)
                guard !Task.isCancelled, desktopCapacity[key] == warning else { return }
                desktopCapacity[key] = nil
                return
            } catch let updated as DesktopSpaceFailure where updated != warning {
                guard !Task.isCancelled, desktopCapacity[key] == warning else { return }
                desktopCapacity[key] = updated
                return
            } catch {
                do { try await Task.sleep(for: retryDelay) } catch { return }
            }
        }
    }

    func powerToggle(_ rt: AccountRuntime) {
        guard canPresentGlobalSheet, runtime(rt.id) === rt else { return }
        if rt.vmState != .stopped { requestPowerAction(.shutdown, for: rt); return }
        if let reason = rt.powerControl.startRefusal { showToast(reason); return }
        rt.start { [weak self, weak rt] result in
            guard let self, let rt, !isQuitting, runtime(rt.id) === rt else { return }
            switch result {
            case .success: showToast("\(rt.config.displayName) 已就绪")
            case .failure(let error):
                // Startup errors and guest timeouts already have a persistent workspace banner.
                if rt.lastError == nil, rt.guestStartupError == nil, rt.vmState == .stopped {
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

    /// Re-checked at the click: a folder that became unusable since the menu opened keeps the current directory.
    @discardableResult
    func openTerminalProject(_ folder: AccountConfig.SharedFolder, in rt: AccountRuntime) -> Bool {
        let name = (folder.hostPath as NSString).lastPathComponent
        if let reason = rt.folderUnavailable(folder) {
            showToast("「\(name)」\(reason.label)，终端仍在原目录")
            return false
        }
        return changeTerminalDirectory(projectGuestPath(folder, in: rt), in: rt, displayName: name)
    }

    /// Changes the terminal directory while refusing blind `cd` injection into a busy TUI foreground process.
    @discardableResult
    func changeTerminalDirectory(_ guestPath: String, in rt: AccountRuntime, displayName: String? = nil) -> Bool {
        switch rt.terminal.requestChangeDirectory(guestPath) {
        case .changed:
            return true
        case .busy(let command):
            _ = CCCopyLink.copyText(command)
            showToast("终端正忙，已复制 cd 命令，退出当前程序后可粘贴")
            return false
        case .invalidPath:
            dialog = .error("无法进入「\(displayName ?? guestPath)」，终端仍在原目录")
            return false
        }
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
            if self.oauthPending == rt.id {
                self.oauthPending = nil
                self.oauthTimer?.invalidate()
                self.oauthTimer = nil
            }
            self.runtimes.removeAll { $0.id == rt.id }
            self.baseSetup?.notifyResourceAvailabilityChanged()
            self.bag[rt.id] = nil
            self.clipboardSessions[rt.id] = nil
            self.clipboardPaused.remove(rt.id)
            self.gatewayRestartRequired.remove(rt.id)
            self.desktopActions[ObjectIdentifier(rt)] = nil
            self.desktopCapacity[ObjectIdentifier(rt)] = nil
            self.desktopReinstallAccounts.remove(rt.id)
            if self.selectedID == rt.id { self.selectedID = self.runtimes.first?.id }
            self.normalizeDefault()
            self.tab = .overview
            if let cleanupError { self.dialog = .error(String(describing: cleanupError)) }
            else { self.showToast("已删除 \(name)") }
        }
    }

    func reset(_ rt: AccountRuntime) {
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
                self.tab = .overview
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

    func exportDiagnostics() {
        guard canPresentGlobalSheet else { return }
        let states = runtimes.map { rt in
            DiagnosticsExporter.AccountState(config: rt.config, vmState: "\(rt.vmState)", netConnected: rt.netConnected,
                                             lastError: rt.lastError, claudeLoggedIn: rt.claude?.loggedIn, claudePlan: rt.claude?.plan,
                                             recentXrayFailures: rt.mode == .fixedNode ? rt.recentXrayFailures : nil)
        }
        maintenance.exportDiagnostics(accounts: states, secretStore: store.secrets.kind, window: AppDelegate.shared?.window)
    }

    func refreshDiskUsage() {
        maintenance.refreshUsage(accounts: runtimes.map { ($0.id, $0.config.displayName) })
    }

    // MARK: folders

    /// 「＋ 添加」: straight to the native folder chooser; the alias is generated (unique among the account's
    /// folders) and the folder is added — sensitive locations still stop at the confirmation alert.
    func pickFolder(for rt: AccountRuntime, in window: NSWindow? = nil) {
        chooseFolder(for: rt, in: window ?? AppDelegate.shared?.window) { [weak self, weak rt] snap in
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
            dialog = .error(issue.description)
            return false
        }
        do {
            let f = try rt.addFolder(snap, sensitiveAck: sensitiveAck, alias: alias)
            showToast(samePathFolderChangeNotice(rt) ?? "已添加 \(FolderPolicy.guestDisplay(projectGuestPath(f, in: rt)))")
            return true
        } catch {
            dialog = .error(UserErrorFormatter.prefixed("添加失败", error))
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

    /// 概览「扩展」 启动 switch: writes the intent; a stopped account is not booted. A timeout is not an
    /// enable error because the intent is written and the card keeps showing the live state.
    func setPlugin(_ id: String, enabled: Bool, for rt: AccountRuntime) {
        let selection = PluginAccountSelection(accountFlag: rt.id.rawValue)
        Task {
            guard runtime(rt.id) === rt else { return }
            do {
                if enabled {
                    _ = try await plugins.enable(id, selection: selection)
                } else {
                    _ = try await plugins.disable(id, selection: selection)
                }
            } catch PluginControlError.timeout where enabled {
            } catch {
                dialog = .error("\(enabled ? "启动" : "停止")扩展失败：\(PluginManager.errorMessage(error))")
            }
        }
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

    // MARK: clipboard bridge (vsock only, foreground account only)

    /// A programmatic focus suspends the account across boots. Deliveries belong to one VM.
    private func clipboardSession(for rt: AccountRuntime) -> ClipboardSession {
        if let session = clipboardSessions[rt.id], session.vm == rt.readyVM { return session }
        let session = ClipboardSession(vm: rt.readyVM)
        if clipboardPaused.contains(rt.id) { session.clipboard.programmaticFocus(rt.id) }
        clipboardSessions[rt.id] = session
        return session
    }

    private func context(for rt: AccountRuntime) -> ClipboardPolicy.Context {
        ClipboardPolicy.Context(syncEnabled: rt.clipboardSyncEnabled,
                                appActive: NSApp.isActive,
                                windowKey: AppDelegate.shared?.window?.isKeyWindow ?? false,
                                isSelectedAccount: selectedID == rt.id,
                                browserVisible: guestDisplayVisible(for: rt))
    }

    private func guestDisplayVisible(for rt: AccountRuntime) -> Bool {
        if visibleTab == .browser {
            if case .app = rt.desktopAppProjection.focus { return false }
            return true
        }
        if visibleTab == .application, rt.desktopAppProjection.installed?.hasWindow == true,
           case .app = rt.desktopAppProjection.focus { return true }
        return false
    }

    /// Host → guest when the pasteboard changed since the last push. Completion always runs.
    /// Suspended after a programmatic focus (oauth_url, terminal link) until `noteUserGesture`.
    func pushHostClipboard(to rt: AccountRuntime, completion: (() -> Void)?) {
        guard rt.lifecycleRefusal == nil else { completion?(); return }
        sendHostClipboard(to: rt, context: context(for: rt), pasteboard: .general, completion: completion)
    }

    func sendHostClipboard(to rt: AccountRuntime, context: ClipboardPolicy.Context, pasteboard: NSPasteboard,
                           completion: (() -> Void)?) {
        let session = clipboardSession(for: rt)
        let changeCount = pasteboard.changeCount
        let readText = { self.hostClipboardText(from: pasteboard, changeCount: changeCount) }
        switch session.clipboard.hostPush(for: rt.id, context: context, guestConnected: rt.guest.isConnected,
                                          changeCount: changeCount, text: readText) {
        case .none:
            // This pasteboard state is already on its way (focus push, timer tick): a ⌘V must not overtake it.
            if let completion, session.waiters[changeCount] != nil {
                session.waiters[changeCount]?.append(completion)
            } else {
                completion?()
            }
        case .tooLarge:
            showToast("剪贴板内容编码后超过 1 MiB，未同步到环境"); completion?()
        case .send(let req):
            let id = rt.id
            session.waiters[changeCount] = completion.map { [$0] } ?? []
            // Capture this delivery's session. A later VM may already be waiting on the same changeCount.
            rt.guest.send(req, timeout: 2) { result in
                if case .failure = result { session.clipboard.hostPushFailed(for: id, changeCount: changeCount) }
                session.waiters.removeValue(forKey: changeCount)?.forEach { $0() }
            }
        }
    }

    private func hostClipboardText(from pasteboard: NSPasteboard, changeCount: Int) -> String? {
        guard let types = pasteboard.types else { return nil }
        let markers = BackupPassphraseClipboard.privateMarkers
        let text: String?
        if !markers.isDisjoint(with: types) {
            // The board-wide string would concatenate marked and unmarked items.
            guard let items = pasteboard.pasteboardItems else { return nil }
            text = items.filter { markers.isDisjoint(with: $0.types) }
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
        clipboardSession(for: rt).clipboard.userGesture(rt.id)
        if clipboardPaused.contains(rt.id) { clipboardPaused.remove(rt.id) }
    }

    /// The app focused `rt`'s browser on its own: suspend host→guest clipboard until the user acts.
    private func programmaticFocus(_ rt: AccountRuntime) {
        clipboardSession(for: rt).clipboard.programmaticFocus(rt.id)
        clipboardPaused.insert(rt.id)
    }

    private func clipboardTick() {
        guard NSApp.isActive, let rt = selected, rt.vmState == .running, guestDisplayVisible(for: rt) else { return }
        pushHostClipboard(to: rt, completion: nil)
    }

    func recordTerminalClipboardCopy(for rt: AccountRuntime, changeCount: Int) {
        guard runtime(rt.id) === rt else { return }
        clipboardSession(for: rt).clipboard.guestWrote(rt.id, changeCount: changeCount)
    }

    private func guestEvent(_ rt: AccountRuntime, _ e: GuestProtocol.Event) {
        switch e {
        case .clipboardChanged(let text):
            guard ClipboardPolicy.mayExchange(context(for: rt)), ClipboardPolicy.fits(text) else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            clipboardSession(for: rt).clipboard.guestWrote(rt.id, changeCount: pb.changeCount) // don't echo it back
        case .oauthURL:
            // cch-guestd already opened the URL in guest Chromium; bring that browser forward — as a
            // programmatic focus, so the host clipboard is not pushed until the user acts in it.
            programmaticFocus(rt)
            AppDelegate.shared?.showMainWindow()
            selectedID = rt.id
            oauthPending = rt.id
            setTab(.browser, byUser: false)
            watchOAuth(rt)
        case .guiReady, .imeState, .pluginForward, .pluginState, .unknown:
            break
        }
    }

    /// Returns to the terminal once `claude_status` reports a login.
    private func watchOAuth(_ rt: AccountRuntime) {
        oauthTimer?.invalidate()
        let started = Date()
        oauthTimer = mainTimer(withTimeInterval: 3, repeats: true) { [weak self, weak rt] t in
            guard let self, let rt, self.oauthPending == rt.id, self.runtime(rt.id) === rt else {
                t.invalidate()
                if let self, self.oauthTimer === t { self.oauthTimer = nil }
                return
            }
            guard Date().timeIntervalSince(started) < 600 else {
                t.invalidate()
                self.oauthTimer = nil
                self.oauthPending = nil
                self.showToast("\(rt.config.displayName) 的登录等待已超时，可在终端重新运行 claude 登录")
                return
            }
            rt.guest.send(.claudeStatus) { [weak self, weak rt] r in
                guard let self, let rt, self.oauthTimer === t,
                      self.runtime(rt.id) === rt,
                      case .success(let body) = r, ClaudeStatus(body: body).loggedIn else { return }
                self.finishOAuth(rt)
            }
        }
    }

    func finishOAuth(_ rt: AccountRuntime) {
        guard oauthPending == rt.id else { return }
        oauthTimer?.invalidate()
        oauthTimer = nil
        oauthPending = nil
        guard runtime(rt.id) === rt else { return }
        if selectedID == rt.id { setTab(.terminal, byUser: false) }
        rt.refreshClaudeStatus()
        showToast("\(rt.config.displayName) 已登录")
    }

    /// 「在终端中登录」 starts `claude` in a new terminal. An existing or connecting terminal
    /// may have a foreground task, so bring it back and let the user start login by hand (#17):
    /// the input gets the focus and the toast names the next step either way (#233).
    func loginInTerminal(_ rt: AccountRuntime) {
        guard !isQuitting, lifecycleAllowed(rt) else { return }
        if rt.vmState != .running {
            guard rt.vmState == .stopped, rt.powerControl.startRefusal == nil else { return }
        }
        selectedID = rt.id
        if rt.terminal.queueCommandForNewSession("claude") {
            setTab(.terminal)
            return
        }
        tab = .terminal
        imeVisible = false
        noteUserGesture(rt)
        showToast("回到命令提示符后输入 claude", duration: 6)
        let v = rt.terminal.view
        DispatchQueue.main.async { [weak self] in
            guard self?.selected === rt, self?.visibleTab == .terminal else { return }
            v.window?.makeFirstResponder(v)
        }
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
            showToast("已取消登录。若仍在等授权码，按 Ctrl+C 再输入 claude", duration: 6)
        } else {
            showToast("已取消登录，可在终端输入 claude 重试")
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
        guard visibleTab == .browser || visibleTab == .application, selected?.vmState == .running else { return }
        if imeVisible {
            closeIME()
        } else {
            imeVisible = true
        }
    }

    func closeIME() {
        imeVisible = false
        if (visibleTab == .browser || visibleTab == .application), let v = selected?.vmView {
            v.window?.makeFirstResponder(v)
        }
    }

    func sendIME(_ text: String) {
        guard let rt = selected, rt.lifecycleRefusal == nil, !text.isEmpty else { return }
        imeVisible = false
        rt.guest.send(.pasteText(text)) { [weak self] r in
            guard let self, self.selected === rt, self.visibleTab == .browser || self.visibleTab == .application,
                  rt.lifecycleRefusal == nil else { return }
            if case .failure(let e) = r { self.dialog = .error("输入失败：\(e)") }
            if let v = rt.vmView { v.window?.makeFirstResponder(v) }
        }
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

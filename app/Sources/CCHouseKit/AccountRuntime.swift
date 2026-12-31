import AppKit
import CCHCore
import CCHGateway
import Combine
import Foundation
@preconcurrency import Virtualization

/// One account: VM + in-process gateway + Xray upstream + guest control channel.
///
/// Network invariant (`fixed_node` / `offline`): the guest's only NIC is the gateway; the gateway
/// starts paused and is only pointed at the account's own upstream. Recoverable failures pause it
/// and retry the same node. A failed reset flush keeps it paused until shutdown. `offline` never arms it.
/// Only an explicit `host_direct` account boots with a VZNAT NIC instead (VMFactory), and upgrading it
/// to `fixed_node` restarts the VM.
///
/// This file is the facade: identity, the published state the UI observes, and the per-engine state.
/// Behavior lives in engine extensions, all on the main actor except the documented queue hops:
/// - `AccountRuntime+Lifecycle`, `+Operations`, `+Maintenance`: VM lifecycle, permits, upgrades.
/// - `AccountRuntime+Network`, `+NodeBinding`, `HostRevocationHandle`: isolation and revocation.
/// - `AccountRuntime+Guest`: guestd session, status and display.
/// - `AccountRuntime+Shares`: shared folders and the share fence.
///
/// Engine state is internal (Swift has no cross-file `private`) so those extensions can share it.
/// Other types use the facade API and never write engine state directly.
@MainActor
final class AccountRuntime: NSObject, ObservableObject, Identifiable, VZVirtualMachineDelegate {
    enum VMState: Equatable { case stopped, starting, running, stopping }

    enum GuestStartup: Equatable { case waiting, ready, timedOut(GuestStartupTimeout) }

    struct InitialConnectAttempt: Equatable {
        let vmID: UUID
        let requestToken: UUID
        let generation: Int
        let deadline: ContinuousClock.Instant
    }

    struct PendingConnectProbe: Equatable {
        let generation: Int
        let result: ProxyProbe.Result
        let sampledAt: Date
    }

    struct PendingExitConfirmation: Equatable {
        let vmID: UUID
        let nodeBindingGeneration: UInt64
        let observedIP: String
    }

    struct PendingAcceptedIP: Equatable {
        let vmID: UUID
        let nodeBindingGeneration: UInt64
        let hostPathEpoch: UInt64
        let exactIP: String
    }

    struct ConsecutiveSocksAuthRejection: Equatable {
        let vmID: UUID
        let nodeReplacementGeneration: UInt64
        let hostPathEpoch: UInt64
        let childSessionID: UUID
    }

    struct GatewayHealthPollToken: Equatable, Sendable {
        let token: UUID
        let gatewayID: ObjectIdentifier
        let vmID: UUID
        let armingEpoch: UInt64
        let netGeneration: Int
    }

    /// Single mutually-exclusive presentation state for a running fixed-node environment's network.
    enum FixedNetworkDisplayState: Equatable {
        case none
        case wakeVerifying
        case connecting
        case disconnected

        /// Whether the guest canvas must stay covered by a network scrim with interactive controls disabled.
        var blocksGuestSurface: Bool { self != .none }
    }

    typealias OperationKind = AccountTxn.Kind
    typealias OperationPermit = AccountTxn.Permit

    nonisolated let id: AccountID
    let paths: CCHPaths
    let store: AccountStore
    let guest: GuestChannel
    lazy var terminal = TerminalSession(runtime: self)
    lazy var plugins = AccountPlugins(runtime: self, gate: netGate)
    lazy var desktopApps = AccountDesktopApps(runtime: self)
    @Published var deferredDesktopGrant: DesktopAppRegistration.Grant?
    @Published var desktopGrantFailed = false

    // MARK: published state

    @Published var config: AccountConfig {
        didSet {
            publishHostRevocation()
            if oldValue.network != config.network || oldValue.proxy != config.proxy {
                desktopApps.permissionChanged()
            }
            if (systemUpgradeSkip != nil || upgradeRetryLock != nil),
               systemUpgradeTarget == nil {
                systemUpgradeSkip = nil
                upgradeRetryLock = nil
                upgradeModifiedPaths = []
            }
        }
    }
    @Published var vmState: VMState = .stopped {
        didSet {
            publishHostRevocation()
            if oldValue != vmState {
                if vmState == .stopped { noticeState = .init() }
                if vmState == .running, !desktopMaintenance, activeBootNetworkOverride == nil,
                   case .skipNextOrdinaryBoot(let target, false) = upgradeRetryLock {
                    upgradeRetryLock = .skipNextOrdinaryBoot(target: target, ordinaryBootActive: true)
                } else if vmState == .stopped,
                          case .skipNextOrdinaryBoot(_, true) = upgradeRetryLock {
                    upgradeRetryLock = nil
                }
                if vmState == .running {
                    refreshNetworkDegraded()
                    reconcileGatewayHealthPolling()
                } else {
                    clearNetworkDegraded()
                }
                plugins.configurationChanged()
                desktopApps.permissionChanged()
            }
        }
    }
    @Published var bootText: String?
    /// General (non-network) runtime error: shared folders, maintenance, VM start/stop failures.
    @Published var lastError: String?
    /// Network-originated error for fixed-node connectivity, gateway revocation, and exit-IP checks.
    @Published var networkError: String?
    @Published private(set) var restorePending: Bool = false
    @Published var restoredFolderNames: [String] = []
    @Published var desktopAppProjection = DesktopAppProjection()

    // MARK: VM lifecycle engine state

    var vm: VZVirtualMachine?
    var readyVM: UUID? {
        didSet { hostRevocation.setActiveVM(readyVM) }
    }
    /// The network mode the live VM was built with (nil while stopped). Differs from `config.network`
    /// only between saving a host_direct → fixed_node upgrade and the restart.
    @Published var bootedMode: NetworkMode? {
        didSet {
            publishHostRevocation()
            if oldValue != bootedMode { desktopApps.permissionChanged() }
        }
    }
    /// The actual CPU/memory allocation of the live VM (nil while stopped).
    @Published var bootedResources: VMResourcePlan?
    @Published var activeBootNetworkOverride: NetworkMode?
    @Published var guiReady = false
    @Published var guestStartup: GuestStartup = .waiting
    var startWaiters: [UUID: [(Result<Void, Error>) -> Void]] = [:]
    var pendingStartCount: Int { readyVM.flatMap { startWaiters[$0]?.count } ?? 0 }
    struct PendingStartYield {
        let id: UUID
        let bootNetworkOverride: NetworkMode?
        var bootPurpose: VMBootPurpose
        let skipUpgrade: Bool
        let task: Task<Void, Never>
        var waiters: [(Result<Void, Error>) -> Void]
    }
    var pendingStartYield: PendingStartYield?
    var desktopMaintenance = false
    var pluginShareRoot: PluginArtifactStore.ShareRoot?
    var pluginStoreUnavailable = false
    var healthTimer: Timer?
    var statusTimer: Timer?
    var waitingForStartToStop = false
    var hardStopInFlight = false
    var hardStopRetryScheduled = false
    var hardStopDeadline: ContinuousClock.Instant?
    /// Set when a VM fails to stop within `hardStopRetryLimit` outside App quit. While set, the VM
    /// reference is retained and all disk/lifecycle actions are refused until the VM actually stops
    /// or cchouse quits, preventing double-mounting or mutating a live ext4 disk.
    @Published var stopWedged = false
    /// Callers of `stop` waiting for the teardown of the current VM.
    var stopWaiters: [() -> Void] = []
    var hostMemoryPressure: () -> HostMemoryPressureLevel = { HostMemoryPressureMonitor.shared.currentLevel }
    var vmResourceLimits: () -> VMResourcePlan.FrameworkLimits = { .current }
    var preparationBlocksStart: () -> Bool = { false }
    /// Returns true when background base provisioning must yield and release its VM before
    /// this account boots. Wired by `AppModel`.
    var needsYieldBeforeStartVM: () -> Bool = { false }
    /// Cancels unfinished background provisioning and waits until its VM is released.
    /// False means the provisioning VM still holds its media: the start is refused.
    var yieldBeforeStartVM: () async -> Bool = { true }

    // MARK: operation and admission state

    @Published var operation: OperationPermit?
    // A trial holds the same lifecycle exclusion, but does not suspend any installed service.
    @Published var pluginEdit: (id: String?, permit: OperationPermit)?
    var pluginBeingEdited: String? { pluginEdit?.id }
    var admissionClosed = false { didSet { publishHostRevocation() } }
    var isAdmissionClosed: Bool { admissionClosed }
    var operationCancel: (() -> Void)?
    /// Store reservation of a plugin edit cancelled while its VM had not confirmed the stop.
    var pluginPermitAfterStop: OperationPermit?
    /// Permit whose owner finished (or failed) while VZ had not confirmed the stop. Outside quit it
    /// stays reserved until teardown proves the VM stopped, so no other writer can take the account.
    var releaseAfterStop: OperationPermit?
    /// Set by a forced stop of a live VM outside quit; cleared by teardown.
    var permitReleaseAwaitsStop = false
    /// Identity only: never released, reserved or used for writes.
    var exitOwnerSnapshot: OperationPermit?

    // MARK: maintenance state

    var upgradeManifest: () -> RuntimeManifest? = { nil }
    var browserManifest: () -> RuntimeManifest? = { nil }
    var browserPackagesReady: ((AccountUpgrade) async throws -> Bool)?
    var readBrowserVersion: (URL) async throws -> String? = { try await LinuxBootFiles.browserVersion(on: $0) }
    var prepareUpgradePackages: (AccountUpgrade) async throws -> Bool = { _ in false }
    // Session-only observations. Neither is an input to maintenance admission or retry policy.
    @Published var systemUpdateIssue: (target: String, reason: SystemUpdateIssue)?
    @Published var browserUpdateIssue: (pair: AccountTxn.BrowserUpdate, reason: BrowserUpdateIssue)?
    @Published var systemUpgradeSkip: SystemUpgradeSkip?
    @Published var upgradeModifiedPaths: [String] = []
    var upgradeTask: Task<Void, Never>? {
        didSet { objectWillChange.send() }
    }
    @Published var browserMaintenance = false
    var canCancelBrowser: Bool { browserMaintenance && canJoinUpgrade }
    var isUpgrading: Bool { upgradeTask != nil }
    var upgradeWaiters: [(Result<Void, Error>) -> Void] = []
    var upgradeRetryLock: UpgradeRetryLock?

    // MARK: network engine state

    /// Host path changes revoke through this from the network watcher queue.
    nonisolated let hostRevocation: HostRevocationHandle
    /// Arming gate for the gateway: closed the instant we enter `.stopping` (see NetGate).
    let netGate: NetGate
    var netGeneration: Int { netGate.current }
    // Gateway commands cannot wait behind a potentially slow Xray launch or exit probe.
    var gatewayQueue: DispatchQueue { hostRevocation.gatewayQueue }
    /// Serializes fast Xray child lifecycle (`start` / `stop`); slow exit probes run on `probeQueue`.
    let netQueue = DispatchQueue(label: "cchouse.net")
    let probeQueue = DispatchQueue(label: "cchouse.probe", attributes: .concurrent)
    nonisolated let probeTracker = ActiveProbeTracker()
    var gateway: Gateway? {
        didSet {
            publishHostRevocation()
            if oldValue !== gateway {
                stopGatewayHealthPolling()
                reconcileGatewayHealthPolling()
            }
        }
    }
    var xray: XraySupervisor
    let networkLog: NetworkEventLog
    private let diagnosticsCoalescer = DiagnosticsRefreshCoalescer()
    var upstream: UpstreamEndpoint?
    var hasNetworkActivity = false
    @Published var noticeState = NetworkNoticeState()
    @Published var netConnected = false {
        didSet {
            if netConnected != oldValue {
                if netConnected {
                    noticeState = .init()
                } else if isFixedNetworkBlocked {
                    noticeState.begin(at: currentMonotonicNow())
                }
                desktopApps.permissionChanged()
                if netConnected {
                    refreshNetworkDegraded()
                    reconcileGatewayHealthPolling()
                } else {
                    clearNetworkDegraded()
                }
            }
        }
    }
    @Published var reconnecting = false
    @Published var retryCount = 0
    @Published var pendingHostPath: NetworkChangeFilter.Signature?
    /// Why the current host outage or wake verification paused this fixed-node environment.
    @Published var hostOutageReason: HostOutageReason?
    /// This VM's gateway failed a reset flush: networking stays paused until the VM stops. Typed so
    /// observers never match the `gatewayFlushFailure` copy; cleared by the next boot and teardown.
    @Published var gatewayFlushFailed = false
    /// Set when the exit IP changed or a risky exit / user-action error paused networking: stay paused until the user explicitly retries.
    @Published var holdForUser = false
    /// Active one-shot initial connect attempt (boot / hot-bind only) with monotonic deadline.
    @Published var initialConnectAttempt: InitialConnectAttempt?
    var initialConnectWatchdog: Task<Void, Never>?
    /// Probe result for the current in-flight connect generation, committed only upon `.connected`.
    var pendingConnectProbe: PendingConnectProbe?
    /// Observed exit IP awaiting explicit user confirmation via「确认并重连」.
    var pendingExitConfirmation: PendingExitConfirmation?
    /// Exact exit IP approved by the user for the current VM, binding generation, and host path epoch.
    var pendingAcceptedIP: PendingAcceptedIP?
    /// Most recent confirmed single-hop SOCKS5 account rejection for consecutive 2-strike hold (#529).
    var lastSocksAuthRejection: ConsecutiveSocksAuthRejection?
    /// Which gateway callbacks belong to the current upstream (see GatewayArming).
    var arming = GatewayArming()
    var armedGeneration: Int?
    var reconnectBackoff = ReconnectBackoff()
    var stabilityCheck: Task<Void, Never>?
    @Published var checking = false
    var recheckRequest: UUID?
    var recheckProbeID: UUID?
    /// Volatile live probe telemetry (latency / checkedAt) kept out of `config.json` when IP/location/ISP are unchanged,
    /// so `config` remains strictly synchronized with disk for `bindingRetry` and optimistic generation locking.
    @Published var liveProbe: AccountConfig.Probe?
    var displayedProbe: AccountConfig.Probe? { liveProbe ?? config.lastProbe }
    /// True when either independent degraded source is active: Xray confirmed config/REALITY/auth
    /// latch (#518) or gateway raw health-stats weak-network evaluator (#517).
    @Published var networkDegraded = false
    var xrayNetworkDegraded = false
    var gatewayNetworkDegraded = false
    var gatewayWeakNetworkState: GatewayWeakNetworkEvaluator.State?
    /// Locks onto the first non-zero Rust gateway generation observed for the active online session.
    var observedGatewayStatsGeneration: UInt64?
    /// Non-published value cache of the latest accepted gateway health-stats evaluation for diagnostics.
    var gatewayHealthSnapshotCache: GatewayHealthSnapshotCache?
    var gatewayHealthPollFailureCount = 0
    var gatewayHealthGenerationMismatchCount = 0
    var degradedExpiryWorkItem: DispatchWorkItem?
    var gatewayHealthPollTimer: Timer?
    var gatewayHealthPollInFlight: GatewayHealthPollToken?
    /// Incremented on every committed node replacement; scopes browser banner dismissal until next swap.
    @Published var nodeReplacementGeneration: UInt64 = 0
    @Published var dismissedDegradedBannerGeneration: UInt64?
    @Published var isBindingFixedNode = false
    /// Proof for a manual retry on the same live VM after a failed node transaction.
    var bindingRetry: (generation: Int, vm: UUID, config: AccountConfig, secret: ProxySecret)?
    var onBindingRetryConfigChanged: (() -> Void)?

    // MARK: guest engine state

    var onGuestEvent: ((AccountRuntime, GuestProtocol.Event) -> Void)?
    var onExternalSessionsRevoked: (() -> Void)?
    @Published var guestBuild: String?
    // A new connection can be running an older daemon, even on the same VM.
    var browserPoweroffGeneration: Int?
    @Published var guestSpace: GuestSpace?
    @Published var claude: ClaudeStatus?
    /// `claude_status` could not be read after retries (guestd slow / claude missing).
    @Published var claudeStatusError: String?
    enum ClaudeQuery {
        case awaitingPing, unsupported, idle, loading(UUID, again: Bool), retry(UUID)
    }
    var claudeQuery: ClaudeQuery = .awaitingPing
    var claudeRetry = 0
    // Never retain the old identity or use a reset time to prove ownership.
    var usageBoundary: Date?
    @Published var externalSessions = 0
    var lastGuestdBootID: String?
    var pingEpoch = UUID()
    var wakeClockSyncTask: Task<Void, Never>?
    var wakeClockSyncID: UUID?
    static let defaultWakeClockSyncDelays: [Duration] = [.zero, .seconds(1), .seconds(3)]
    var hostTimeZoneIdentifier: () -> String = { TimeZone.autoupdatingCurrent.identifier }
    var lastSyncedGuestTimeZone: String?
    var geoSyncGeneration: UInt64 = 0
    /// Backing scale of the screen showing this account (1 or 2); follows the window between screens.
    var displayScale = DisplayMetrics.scale(of: NSScreen.main)
    var confirmedDisplayScale: Int?
    var displayScaleGeneration: UInt64 = 0
    /// The App's effective appearance, mirrored into the guest's GTK theme and Chromium.
    var colorScheme = GuestColorScheme.light
    /// One-shot waiters for the guest's next `clipboard_changed` (control `guest_clipboard_wait`).
    var clipboardWaiters: [UUID: (String?) -> Void] = [:]
    var clipboardSyncEnabled: Bool { true }
    /// Whether this guestd accepts `scroll` (uinput hi-res wheel); `.fallback` maps to wheel lines.
    enum ScrollSupport { case unknown, uinput, fallback }
    var guestScroll: ScrollSupport = .unknown
    /// Guest IBus bridge state (`ping.ime_bridge` + `ime_state` events); `.inactive` until this guestd says otherwise.
    var imeState: GuestIMEState = .inactive
    var vmView: GuestDisplayView?
    let displayHostCoordinator = GuestDisplayHostCoordinator()

    // MARK: share engine state

    /// Shared folders refused at the last boot / hot-mount (folder id → reason); need re-authorization.
    @Published var folderIssues: [String: String] = [:]
    /// Overview observations are transient. Never turn them into mount failures or permission decisions.
    @Published var changedFolderIDs: Set<String> = []
    /// Open fds of the folders currently shared with the VM (see VMFactory.share).
    var folderPins: [String: PinnedFolder] = [:] {
        didSet { mountedShares = Set(folderPins.keys) }
    }
    /// Share names this boot actually mounted (nil while stopped). A folder missing at boot is skipped
    /// and stays unmounted even if its Mac path comes back mid-run.
    @Published var mountedShares: Set<String>?
    var unconfirmedBirths: [String: [ShareBirth: FolderIdentity]] = [:]
    var lastShareMountError: String?
    var transferShare: (url: URL, readOnly: Bool)?
    lazy var shareFence = ShareFenceCoordinator(send: { [weak self] request, timeout in
        guard let self else { throw RuntimeError("环境已停止") }
        return try await self.guest.sendAsync(request, timeout: timeout)
    }, onSettled: { [weak self] in
        self?.unconfirmedBirths.removeAll()
        self?.objectWillChange.send()
    }, binds: { [weak self] in
        guard let self, self.config.samePath else { return (false, []) }
        let specs = self.config.sharedFolders.compactMap { folder -> GuestProtocol.BindSpec? in
            guard folder.shareName != AttachCwd.reservedShare, let pin = self.folderPins[folder.shareName],
                  pin.path.utf8.elementsEqual(folder.hostPath.utf8) else { return nil }
            return .init(shareName: folder.shareName, hostPath: pin.path, readOnly: folder.readOnly)
        }
        return (true, specs)
    }, mount: { [weak self] replace in
        self?.shareSnapshot(replace: replace)
    })

    // MARK: test hooks

    #if DEBUG
    var onStartVMForTesting: ((VMResourcePlan, VMBootPurpose, ((Result<Void, Error>) -> Void)?) -> Bool)?
    var onStopForTesting: ((@escaping () -> Void) -> Void)?
    var stopTargetForTesting: StopTarget?
    var stopGraceForTesting: TimeInterval?
    var acpiDelayForTesting: TimeInterval?
    var hardStopRetryLimitForTesting: Duration?
    var hardStopRetryIntervalForTesting: TimeInterval?
    var probeHelperOverrideForTesting: URL?
    var probeSigkillGraceForTesting: TimeInterval?
    var startUpstreamForTesting: (@Sendable (ProxySecret, @escaping @Sendable (Int32) -> Void) throws -> UpstreamEndpoint)?
    var startUpstreamSessionForTesting: (@Sendable (ProxySecret, @escaping @Sendable (Int32) -> Void) throws -> XraySupervisor.LaunchSession)?
    var xrayDiagnosticsDrainDelayForTesting: TimeInterval?
    var onGatewaySetProxyForTesting: (@Sendable (UpstreamEndpoint) -> Void)?
    var reconnectBackoffDelayForTesting: TimeInterval?
    var initialConnectTimeoutForTesting: Duration?
    var monotonicNowForTesting: (() -> ContinuousClock.Instant)?
    var gatewayHealthPollIntervalForTesting: TimeInterval?
    var fetchGatewayHealthStatsForTesting: ((Gateway, @escaping @Sendable (Result<Gateway.HealthStats, Gateway.Failure>) -> Void) -> Void)?
    var gatewayHealthPollStartCountForTesting = 0
    var runUpgradeForTesting: ((@escaping @Sendable (String) -> Void) async throws -> ProvisioningResult)?
    var wakeClockSyncDelaysForTesting: [Duration]?
    var guestClockSyncAttemptForTesting: (@MainActor () async -> Bool)?
    private(set) var isUIPreviewAccount = false
    private(set) var isShowcasePreviewAccount = false

    func setUpstreamForTesting(_ ep: UpstreamEndpoint?) { upstream = ep }
    func setNetConnectedForTesting(_ connected: Bool) { netConnected = connected }
    func launchXrayForTesting(_ p: Process, config: Data = Data()) throws {
        try xray.launch(p, config: config)
    }
    func runOnNetQueueForTesting(_ work: @escaping @Sendable () -> Void) {
        hasNetworkActivity = true
        netQueue.async(execute: work)
    }

    func applyUIPreviewState(mode: NetworkMode, claude: ClaudeStatus?, externalSessions: Int = 0, showcase: Bool = false) {
        isUIPreviewAccount = true
        isShowcasePreviewAccount = showcase
        vmState = .running
        bootedMode = mode
        netConnected = mode == .fixedNode
        guiReady = true
        bootText = nil
        guestStartup = .ready
        self.externalSessions = externalSessions
        if let claude {
            self.claude = claude
        }
    }
    #endif

    init(config: AccountConfig, store: AccountStore, netGate: NetGate = .init(),
         guest: GuestChannel? = nil) {
        self.netGate = netGate
        self.hostRevocation = HostRevocationHandle(netGate: netGate)
        self.guest = guest ?? GuestChannel()
        self.config = config
        self.id = config.id
        self.store = store
        self.paths = store.paths
        self.xray = XraySupervisor(logURL: store.paths.logsDir(config.id).appendingPathComponent("xray.log"),
                                   pidfile: XraySupervisor.pidfile(runDir: store.paths.runDir, owner: config.id.rawValue))
        self.networkLog = NetworkEventLog(url: store.paths.logsDir(config.id).appendingPathComponent("network.log"))
        self.restorePending = store.isRestorePending(config.id)
        self.restoredFolderNames = store.restoredFolderNames(config.id)
        super.init()
        let coalescer = diagnosticsCoalescer
        self.xray.onDiagnosticsUpdated = { [weak self] in
            coalescer.schedule { [weak self] in
                self?.refreshNetworkDegraded()
            }
        }
        _ = plugins // wire NetGate revocation → probe cancellation from construction
        store.desktopCatalog.attach(self)
    }

    // MARK: projections

    var mode: NetworkMode { config.network }
    var isTwoHop: Bool { config.proxy?.mode == "two_hop" }
    var phase: AccountPhase {
        guard vmState == .running else { return .stopped }
        if bootedMode == .offline { return .offline }
        // host_direct has no gateway connection to lose: running is "online" (UI uses `mode`).
        guard bootedMode == .fixedNode else { return .online }
        return netConnected ? .online : .pausedDisconnected
    }
    /// Base predicate: fixed-node VM is running and gateway has not confirmed connectivity.
    var isFixedNetworkBlocked: Bool {
        vmState == .running && bootedMode == .fixedNode && !netConnected
    }

    /// True while a granted one-shot initial connect attempt (boot or hot-bind) is still in flight for the live VM & generation.
    var isInitialConnectActive: Bool {
        guard let attempt = initialConnectAttempt,
              let vmID = readyVM,
              attempt.vmID == vmID,
              attempt.generation == netGeneration,
              netGate.acceptsTraffic,
              !netConnected else {
            return false
        }
        return true
    }

    /// Unified, non-recursive presentation projection for a running fixed-node network.
    /// Priority: terminal/explicit block > sleep/wake verification > granted initial connect > real disconnect.
    var fixedNetworkDisplayState: FixedNetworkDisplayState {
        guard isFixedNetworkBlocked else { return .none }
        if gatewayFlushFailed || holdForUser || networkError != nil {
            return .disconnected
        }
        if hostOutageReason == .sleep && (pendingHostPath != nil || reconnecting) {
            return .wakeVerifying
        }
        if pendingHostPath != nil {
            return .disconnected
        }
        if isInitialConnectActive {
            return .connecting
        }
        return .disconnected
    }

    /// Public guest-surface network scrim predicate: covers the guest canvas and disables interactive controls
    /// across wake verification, initial connect, and real disconnect.
    var showsGuestNetworkScrim: Bool { fixedNetworkDisplayState.blocksGuestSurface }
    /// Red disconnect state (excludes neutral wake verification and initial connect).
    var showsDisconnect: Bool { fixedNetworkDisplayState == .disconnected }
    /// Neutral wake-verification state: running fixed-node environment paused solely by Mac
    /// sleep/wake while awaiting path settle or exit-IP verification.
    var showsWakeVerification: Bool { fixedNetworkDisplayState == .wakeVerifying }
    /// Neutral initial-connect state for a newly booted or freshly hot-bound fixed node.
    var showsConnecting: Bool { fixedNetworkDisplayState == .connecting }
    /// Workspace connection notice: suppressed while the initial boot overlay (`bootText != nil`)
    /// is still covering the workspace so two neutral progress indicators never stack on screen.
    /// Real failures (`showsDisconnect` / `guestStartupError`) still surface immediately.
    var showsConnectingBanner: Bool { showsConnecting && bootText == nil }
    /// True while a fixed-node environment is starting or in its neutral initial-connect phase
    /// with `bootText` suppressing the connection notice; non-network `lastError` banners are deferred
    /// so boot/initial-connect never flashes red for a non-network notice (e.g. a rejected shared folder).
    /// Real disconnects (`showsDisconnect`), startup errors (`guestStartupError`), gateway restart notices,
    /// and non-fixed-node modes are never suppressed.
    var defersGeneralErrorBanner: Bool {
        (vmState == .starting && bootedMode == .fixedNode)
            || (showsConnecting && bootText != nil)
    }
    /// General (non-network) error eligible for the workspace banner.
    var workspaceBannerError: String? {
        if defersGeneralErrorBanner { return nil }
        // Once the stop is confirmed after all, restarting cchouse is no longer needed.
        let error = lastError == PowerControlSpec.stopFailedRefusal && !stopWedged ? nil : lastError
        return error ?? (desktopGrantFailed ? DesktopAppUX.grantFailure : nil)
    }
    var awaitingGuestStartup: Bool { vmState == .starting || (vmState == .running && guestStartup == .waiting) }
    var guestStartupError: String? { guestStartupTimeout?.description }
    var guestStartupTimeout: GuestStartupTimeout? {
        guard vmState == .running, case .timedOut(let error) = guestStartup else { return nil }
        return error
    }

    /// True when the account is currently running with fewer resources than required by Claude Desktop.
    var needsRestartForDesktopResources: Bool {
        guard vmState == .running else { return false }
        if let bootedResources { return !bootedResources.satisfies(.desktopApp) }
        return desktopAppProjection.admission == .memoryRequired
    }

    var pluginDeviceAttached: Bool { pluginShareRoot != nil }
    var pluginAdmissionClosed: Bool { admissionClosed }
    private var networkHold: Bool { gatewayFlushFailed || pendingHostPath != nil || holdForUser }

    // A recovered gateway can forward plugin traffic while the retry count is still retained.
    // Desktop launches must wait for the whole stability window.
    var pluginNetworkPaused: Bool { networkHold || (!netConnected && reconnectBackoff.attempts > 0) }
    var desktopNetworkPaused: Bool { networkHold || reconnectBackoff.attempts > 0 }

    var allowsDesktopControl: Bool { vmState == .running && !admissionClosed }

    /// The handshake must also check channel and proxy idleness immediately before redial.
    var allowsDesktopRedial: Bool {
        allowsDesktopControl && lifecycleRefusal == nil && operation == nil && pluginEdit == nil &&
            (shareFence.peer == nil || shareFence.settledRevision == shareFence.revision)
    }

    var desktopNetworkReady: Bool {
        guard vmState == .running, !admissionClosed, !desktopMaintenance,
              activeBootNetworkOverride == nil, !desktopNetworkPaused else { return false }
        return (mode == .hostDirect && bootedMode == .hostDirect) ||
            (mode == .fixedNode && bootedMode == .fixedNode && netConnected && config.proxy?.isPendingBinding == false)
    }

    func desktopNetworkTicket() -> @Sendable () -> Bool {
        if bootedMode == .hostDirect { return { true } }
        let gate = netGate
        let generation = armedGeneration
        return { generation.map(gate.forwardingIsCurrent) == true }
    }

    // MARK: account

    /// Hidden while the restore is still running. A failed one can keep its permit until the VM's stop is confirmed.
    var showsRestorePendingNote: Bool {
        restorePending && (operation?.kind != .restore || releaseAfterStop != nil)
    }

    func refreshRestoreMarkers() {
        restorePending = store.isRestorePending(id)
        restoredFolderNames = store.restoredFolderNames(id)
    }

    @discardableResult
    func rename(to rawDisplayName: String) throws -> AccountConfig {
        if let refusal = powerControl.renameRefusal { throw RuntimeError(refusal) }
        let committed = try store.rename(config, to: rawDisplayName)
        config = committed
        return committed
    }

    // MARK: VZVirtualMachineDelegate

    // Kept in the class body with the conformance: the delegate calls arrive off the main actor and
    // are matched against the live machine before the lifecycle engine tears anything down.
    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        let which = ObjectIdentifier(virtualMachine)
        Task { @MainActor [self] in
            guard isCurrent(which) else { return }
            teardown(error: nil)
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        let which = ObjectIdentifier(virtualMachine)
        let message = UserErrorFormatter.prefixed("环境异常停止", error)
        Task { @MainActor [self] in
            guard isCurrent(which) else { return }
            teardown(error: message)
        }
    }
}

struct RuntimeError: Error, CustomStringConvertible, LocalizedError {
    let description: String
    init(_ d: String) { description = d }
    var errorDescription: String? { description }
}

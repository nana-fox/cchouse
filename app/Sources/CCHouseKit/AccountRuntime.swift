import AppKit
import CCHCore
import CCHGateway
import Combine
import Foundation
import os
@preconcurrency import Virtualization

/// One account: VM + in-process gateway + Xray upstream + guest control channel.
///
/// Network invariant (`fixed_node` / `offline`): the guest's only NIC is the gateway; the gateway
/// starts paused and is only pointed at the account's own upstream. Recoverable failures pause it
/// and retry the same node. A failed reset flush keeps it paused until shutdown. `offline` never arms it.
/// Only an explicit `host_direct` account boots with a VZNAT NIC instead (VMFactory), and upgrading it
/// to `fixed_node` restarts the VM.
/// What a host path change revokes, usable from any thread (#135). The main actor publishes whether a
/// fixed-node network is live and its gateway; the network watcher queue revokes through this without
/// waiting for the main actor, which reconciles the rest of the account state afterwards.
///
/// The latest host path epoch lives under the same lock as the outage latch and the connect
/// generation, so ending an outage, starting a connection and admitting its gateway command are each
/// bound to one host path: a switch or loss in between makes them fail instead of re-arming.
final class HostRevocationHandle: @unchecked Sendable {
    /// A connection attempt whose host path has changed since it was authorized.
    struct HostPathSuperseded: Error {}
    /// A connection attempt whose VM gateway already failed a reset flush.
    struct FlushFailed: Error {}

    let netGate: NetGate
    let gatewayQueue = DispatchQueue(label: "cchouse.gateway.commands")
    private let lock = NSLock()
    private var armed = false
    private var gateway: Gateway?
    /// Latched for the current host outage, by either side; only a bound connection or the end of the
    /// outage at the current epoch clears it.
    private var revoked = false
    /// The generation an off-main revocation produced, until the main actor reconciles it.
    private var revokedGeneration: Int?
    private var hostEpoch: UInt64 = 0
    private var hostPathUsable = true
    private var activeVM: UUID?
    private var flushFailedVM: UUID?
    // Both accesses are on gatewayQueue, ordered with setProxy and pause.
    private var gatewayArming: (vm: UUID, epoch: UInt64, generation: Int)?

    init(netGate: NetGate) { self.netGate = netGate }

    func recordGatewayArming(vm: UUID, epoch: UInt64, generation: Int) {
        dispatchPrecondition(condition: .onQueue(gatewayQueue))
        gatewayArming = (vm, epoch, generation)
    }

    func gatewayPaused(vm: UUID, epoch: UInt64? = nil) {
        dispatchPrecondition(condition: .onQueue(gatewayQueue))
        guard let arming = gatewayArming, arming.vm == vm,
              epoch.map({ arming.epoch == $0 }) ?? true else { return }
        netGate.revokeForwarding(ifCurrent: arming.generation)
    }

    var currentHostEpoch: UInt64 { lock.withLock { hostEpoch } }

    func setActiveVM(_ vm: UUID?) {
        lock.withLock {
            activeVM = vm
            if vm == nil || flushFailedVM != vm {
                flushFailedVM = nil
            }
        }
    }

    /// Any thread (gatewayQueue): latches a terminal reset-flush failure for `vm` and immediately
    /// closes `netGate` so no queued `setProxy` or `applyNewNode` can re-arm this VM.
    func markFlushFailed(vm: UUID?) {
        lock.withLock {
            guard let vm else {
                if activeVM == nil { netGate.close() }
                return
            }
            if activeVM == nil || activeVM == vm {
                flushFailedVM = vm
                netGate.close()
            }
        }
    }

    func isFlushFailed(for vm: UUID?) -> Bool {
        lock.withLock {
            guard let vm, let failed = flushFailedVM else { return false }
            return failed == vm
        }
    }

    /// Main actor. Disarming also ends any outage latch.
    func publish(armed: Bool, gateway: Gateway?) {
        lock.withLock {
            self.armed = armed
            self.gateway = gateway
            if !armed { revoked = false; revokedGeneration = nil }
        }
    }

    /// Any thread (the watcher queue): records the event and, for a switch or loss, revokes the
    /// authorization once per host outage and queues the gateway pause.
    @discardableResult
    func hostPathChanged(_ change: HostPathChange) -> Bool {
        var target: Gateway?
        let revokedNow = lock.withLock { () -> Bool in
            hostEpoch = max(hostEpoch, change.epoch)
            hostPathUsable = change.usable
            guard change.revokes, armed, !revoked, netGate.acceptsTraffic else { return false }
            revoked = true
            revokedGeneration = netGate.advance()
            target = gateway
            return true
        }
        if let target { gatewayQueue.async { _ = target.pause() } }
        return revokedNow
    }

    /// Main actor, on invalidation. True when an off-main revocation already covers this outage and
    /// nothing re-armed since, so the caller must neither advance the gate nor pause again.
    func claimForMainActor() -> Bool {
        lock.withLock {
            defer { revoked = true; revokedGeneration = nil }
            guard revoked, let revokedGeneration else { return false }
            return netGate.current == revokedGeneration
        }
    }

    /// Main actor: ends the host outage if the path is usable and still the one at `expectedHostEpoch`
    /// (any epoch when nil). False means the caller's view is stale and the outage stays.
    @discardableResult
    func endOutage(expectedHostEpoch: UInt64?) -> Bool {
        lock.withLock {
            guard hostPathUsable, expectedHostEpoch.map({ $0 == hostEpoch }) ?? true else { return false }
            revoked = false
            revokedGeneration = nil
            return true
        }
    }

    enum ConnectAuthorization {
        case granted(generation: Int, hostEpoch: UInt64)
        /// The Mac has no usable path: wait for its restoration like any other outage.
        case hostPathUnusable
        /// The path moved past the caller's epoch; that newer event settles the account.
        case superseded
    }

    /// Main actor: authorizes a connection attempt on the current host path. When granted the latch is
    /// cleared and the new generation taken in the same critical section a revocation would use.
    func beginConnect(expectedHostEpoch: UInt64?) -> ConnectAuthorization {
        lock.withLock {
            if let activeVM, flushFailedVM == activeVM { return .superseded }
            guard hostPathUsable else { return .hostPathUnusable }
            guard expectedHostEpoch.map({ $0 == hostEpoch }) ?? true else { return .superseded }
            revoked = false
            revokedGeneration = nil
            return .granted(generation: netGate.advance(), hostEpoch: hostEpoch)
        }
    }

    /// Gateway queue, right before `setProxy`: the generation and the host path must both be current.
    func admit(_ generation: Int, hostEpoch: UInt64) throws {
        try lock.withLock {
            if let activeVM, flushFailedVM == activeVM { throw FlushFailed() }
            try netGate.admit(generation)
            guard hostPathUsable, hostEpoch == self.hostEpoch else { throw HostPathSuperseded() }
        }
    }
}

@MainActor
final class AccountRuntime: NSObject, ObservableObject, Identifiable, VZVirtualMachineDelegate {
    enum VMState: Equatable { case stopped, starting, running, stopping }

    private enum GuestStartup: Equatable { case waiting, ready, timedOut(GuestStartupTimeout) }

    enum GuestStartupTimeout: LocalizedError, CustomStringConvertible {
        case ordinary, boundFixedNode, filesystemDamaged

        var title: String {
            switch self {
            case .ordinary: return "环境未响应"
            case .boundFixedNode: return "已绑定网络，环境未响应"
            case .filesystemDamaged: return "环境磁盘文件系统损坏"
            }
        }

        var description: String {
            self == .filesystemDamaged ? "\(title)，无法正常启动。" : "\(title)，请重启后再试。"
        }
        var errorDescription: String? { description }
    }

    /// Only the tail of this boot's console (truncated when the VM is built) is read.
    nonisolated static let consoleTailBytes = 64 * 1024

    /// At most `limit` bytes from the end, even while the guest keeps appending.
    nonisolated static func consoleTail(_ log: URL, limit: Int = consoleTailBytes, afterSeek: () -> Void = {}) -> Data? {
        guard limit > 0, let handle = try? FileHandle(forReadingFrom: log) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd(), end > 0,
              (try? handle.seek(toOffset: end - min(end, UInt64(limit)))) != nil else { return nil }
        afterSeek()
        return try? handle.read(upToCount: limit)
    }

    /// Root filesystem mount failure or ext4 damage, read after a startup timeout only.
    /// A log not written since `bootStarted` is left over from an earlier boot and is ignored.
    /// Generic mount failures count only when they name the root filesystem.
    nonisolated static func consoleShowsFilesystemDamage(_ log: URL, since bootStarted: Date?,
                                                         limit: Int = consoleTailBytes) -> Bool {
        guard let bootStarted,
              let modified = (try? FileManager.default.attributesOfItem(atPath: log.path))?[.modificationDate] as? Date,
              modified >= bootStarted, let tail = consoleTail(log, limit: limit) else { return false }
        return String(decoding: tail, as: UTF8.self).split(whereSeparator: \.isNewline).contains { line in
            line.contains("(initramfs)") || line.contains("EXT4-fs error") || line.contains("Structure needs cleaning")
                || (line.contains("Failed to mount") && namesRootFilesystem(line))
        }
    }

    private nonisolated static func namesRootFilesystem(_ line: Substring) -> Bool {
        if line.contains("root file system") || line.contains("root filesystem") { return true }
        return line.split(whereSeparator: \.isWhitespace).contains { word in
            let token = word.drop { $0 == "(" }.reversed().drop { ".,:;)".contains($0) }.reversed()
            return ["sysroot", "/sysroot", "sysroot.mount"].contains(String(token))
        }
    }

    struct BoundNodeStartupError: Error, CustomStringConvertible {
        let cause: Error
        var description: String { "已绑定网络，启动失败：\(cause)" }
    }

    enum StartDisposition: Equatable {
        case run, finishStop, startFailed, stopDetached, discard
    }

    enum StopDisposition: Equatable { case waitForStart, requestGraceful }

    nonisolated static func beginStopping(_ state: inout VMState) -> StopDisposition? {
        switch state {
        case .starting:
            state = .stopping
            return .waitForStart
        case .running:
            state = .stopping
            return .requestGraceful
        case .stopped, .stopping:
            return nil
        }
    }

    nonisolated static func startDisposition(isCurrent: Bool, state: VMState, succeeded: Bool) -> StartDisposition {
        guard isCurrent else { return succeeded ? .stopDetached : .discard }
        switch state {
        case .starting: return succeeded ? .run : .startFailed
        case .stopping: return .finishStop
        case .stopped, .running: return .discard
        }
    }

    /// A finished `machine.start`: the only place that publishes `.running`, and only for the current machine
    /// still `.starting`. A stop or upgrade that began meanwhile wins (no bounce back to `.running`).
    nonisolated static func settleStart(_ state: inout VMState, isCurrent: Bool, succeeded: Bool) -> StartDisposition {
        let action = startDisposition(isCurrent: isCurrent, state: state, succeeded: succeeded)
        if action == .run { state = .running }
        return action
    }

    @Published private(set) var config: AccountConfig {
        didSet {
            publishHostRevocation()
            if oldValue.network != config.network || oldValue.proxy != config.proxy {
                desktopApps.permissionChanged()
            }
            if (systemUpgradeSkip != nil || upgradeRetryLock != nil),
               let target = upgradeManifest()?.diskID, !config.needsSystemUpgrade(to: target) {
                systemUpgradeSkip = nil
                upgradeRetryLock = nil
                upgradeModifiedPaths = []
            }
        }
    }
    @Published private(set) var vmState: VMState = .stopped {
        didSet {
            publishHostRevocation()
            if oldValue != vmState {
                if vmState == .running, !desktopMaintenance, activeBootNetworkOverride == nil,
                   case .skipNextOrdinaryBoot(let target, false) = upgradeRetryLock {
                    upgradeRetryLock = .skipNextOrdinaryBoot(target: target, ordinaryBootActive: true)
                } else if vmState == .stopped,
                          case .skipNextOrdinaryBoot(_, true) = upgradeRetryLock {
                    upgradeRetryLock = nil
                }
                if vmState != .running {
                    clearNetworkDegraded()
                }
                plugins.configurationChanged()
                desktopApps.permissionChanged()
            }
        }
    }
    @Published private(set) var netConnected = false {
        didSet {
            if netConnected != oldValue {
                desktopApps.permissionChanged()
                if netConnected {
                    refreshNetworkDegraded()
                } else {
                    clearNetworkDegraded()
                }
            }
        }
    }
    /// True when the current Xray child's 60s sliding window reports high-frequency upstream/TLS/auth failures.
    @Published private(set) var networkDegraded = false
    /// Incremented on every committed node replacement; scopes browser banner dismissal until next swap.
    @Published private(set) var nodeReplacementGeneration: UInt64 = 0
    @Published private(set) var dismissedDegradedBannerGeneration: UInt64?
    @Published private(set) var retryCount = 0
    @Published private(set) var reconnecting = false
    @Published var bootText: String?
    @Published private(set) var isBindingFixedNode = false
    @Published private(set) var guiReady = false
    @Published private var guestStartup: GuestStartup = .waiting
    @Published private(set) var guestBuild: String?
    @Published private(set) var activeBootNetworkOverride: NetworkMode?
    @Published private(set) var restorePending: Bool = false
    @Published private(set) var restoredFolderNames: [String] = []
    @Published private(set) var claude: ClaudeStatus?
    @Published var lastError: String?
    @Published private(set) var externalSessions = 0
    @Published private(set) var checking = false
    /// Volatile live probe telemetry (latency / checkedAt) kept out of `config.json` when IP/location/ISP are unchanged,
    /// so `config` remains strictly synchronized with disk for `bindingRetry` and optimistic generation locking.
    @Published private(set) var liveProbe: AccountConfig.Probe?
    var displayedProbe: AccountConfig.Probe? { liveProbe ?? config.lastProbe }
    /// Shared folders refused at the last boot / hot-mount (folder id → reason); need re-authorization.
    @Published private(set) var folderIssues: [String: String] = [:]
    /// Open fds of the folders currently shared with the VM (see VMFactory.share).
    private var folderPins: [String: PinnedFolder] = [:] {
        didSet { mountedShares = Set(folderPins.keys) }
    }
    /// Share names this boot actually mounted (nil while stopped). A folder missing at boot is skipped
    /// and stays unmounted even if its Mac path comes back mid-run.
    @Published private(set) var mountedShares: Set<String>?
    private var unconfirmedBirths: [String: [ShareBirth: FolderIdentity]] = [:]
    private(set) var lastShareMountError: String?
    private var lastGuestdBootID: String?
    private var pingEpoch = UUID()
    var onExternalSessionsRevoked: (() -> Void)?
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
    /// `claude_status` could not be read after retries (guestd slow / claude missing).
    @Published private(set) var claudeStatusError: String?
    /// The network mode the live VM was built with (nil while stopped). Differs from `config.network`
    /// only between saving a host_direct → fixed_node upgrade and the restart.
    @Published private(set) var bootedMode: NetworkMode? {
        didSet {
            publishHostRevocation()
            if oldValue != bootedMode { desktopApps.permissionChanged() }
        }
    }
    /// The actual CPU/memory allocation of the live VM (nil while stopped).
    @Published private(set) var bootedResources: VMResourcePlan?
    var hostMemoryPressure: () -> HostMemoryPressureLevel = { HostMemoryPressureMonitor.shared.currentLevel }
    var vmResourceLimits: () -> VMResourcePlan.FrameworkLimits = { .current }
    var hostTimeZoneIdentifier: () -> String = { TimeZone.autoupdatingCurrent.identifier }
    private(set) var lastSyncedGuestTimeZone: String?
    private var geoSyncGeneration: UInt64 = 0
    #if DEBUG
    var onStartVMForTesting: ((VMResourcePlan, VMBootPurpose, ((Result<Void, Error>) -> Void)?) -> Bool)?
    var onStopForTesting: ((@escaping () -> Void) -> Void)?
    var stopTargetForTesting: StopTarget?
    var stopGraceForTesting: TimeInterval?
    var hardStopRetryLimitForTesting: Duration?
    var hardStopRetryIntervalForTesting: TimeInterval?
    var probeHelperOverrideForTesting: URL?
    var probeSigkillGraceForTesting: TimeInterval?
    var startUpstreamForTesting: (@Sendable (ProxySecret, @escaping @Sendable (Int32) -> Void) throws -> UpstreamEndpoint)?
    var onGatewaySetProxyForTesting: (@Sendable (UpstreamEndpoint) -> Void)?
    var reconnectBackoffDelayForTesting: TimeInterval?
    func setUpstreamForTesting(_ ep: UpstreamEndpoint?) { upstream = ep }
    func setNetConnectedForTesting(_ connected: Bool) { netConnected = connected }
    func launchXrayForTesting(_ p: Process, config: Data = Data()) throws {
        try xray.launch(p, config: config)
    }
    func runOnNetQueueForTesting(_ work: @escaping @Sendable () -> Void) {
        hasNetworkActivity = true
        netQueue.async(execute: work)
    }
    #endif

    /// True when the account is currently running with fewer resources than required by Claude Desktop.
    var needsRestartForDesktopResources: Bool {
        guard vmState == .running else { return false }
        if let bootedResources { return !bootedResources.satisfies(.desktopApp) }
        return desktopAppProjection.admission == .memoryRequired
    }

    /// Whether this guestd accepts `scroll` (uinput hi-res wheel); `.fallback` maps to wheel lines.
    enum ScrollSupport { case unknown, uinput, fallback }
    var guestScroll: ScrollSupport = .unknown
    /// Guest IBus bridge state (`ping.ime_bridge` + `ime_state` events); `.inactive` until this guestd says otherwise.
    private(set) var imeState: GuestIMEState = .inactive

    func applyIMEState(_ state: GuestIMEState) {
        imeState = state
        vmView?.updateGuestIMEState(state)
    }

    nonisolated let id: AccountID
    var mode: NetworkMode { config.network }
    var phase: AccountPhase {
        guard vmState == .running else { return .stopped }
        if bootedMode == .offline { return .offline }
        // host_direct has no gateway connection to lose: running is "online" (UI uses `mode`).
        guard bootedMode == .fixedNode else { return .online }
        return netConnected ? .online : .pausedDisconnected
    }
    /// The 已暂停联网 banner: fixed-node VM running, gateway paused, and not still in first boot.
    var showsDisconnect: Bool { vmState == .running && bootedMode == .fixedNode && !netConnected && bootText == nil }
    /// Neutral wake-verification state: running fixed-node environment paused solely by Mac
    /// sleep/wake while awaiting path settle or exit-IP verification.
    var showsWakeVerification: Bool {
        showsDisconnect
            && hostOutageReason == .sleep
            && (pendingHostPath != nil || reconnecting)
            && !holdForUser
            && !gatewayFlushFailed
            && lastError == nil
    }
    var awaitingGuestStartup: Bool { vmState == .starting || (vmState == .running && guestStartup == .waiting) }
    var guestStartupError: String? { guestStartupTimeout?.description }
    private var guestStartupTimeout: GuestStartupTimeout? {
        guard vmState == .running, case .timedOut(let error) = guestStartup else { return nil }
        return error
    }
    var isTwoHop: Bool { config.proxy?.mode == "two_hop" }

    let paths: CCHPaths
    let store: AccountStore
    var clipboardSyncEnabled: Bool { true }
    private(set) var vm: VZVirtualMachine?
    private var gateway: Gateway? { didSet { publishHostRevocation() } }
    private var xray: XraySupervisor
    private let networkLog: NetworkEventLog
    private let diagnosticsCoalescer = DiagnosticsRefreshCoalescer()
    private var degradedExpiryWorkItem: DispatchWorkItem?

    private final class DiagnosticsRefreshCoalescer: @unchecked Sendable {
        private let lock = NSLock()
        private var scheduled = false

        func schedule(onMain body: @escaping @MainActor () -> Void) {
            let shouldDispatch = lock.withLock { () -> Bool in
                guard !scheduled else { return false }
                scheduled = true
                return true
            }
            guard shouldDispatch else { return }
            DispatchQueue.main.async { [weak self] in
                self?.lock.withLock { self?.scheduled = false }
                body()
            }
        }
    }

    var recentXrayFailures: XrayDiagnostics.RecentFailureSummary { xray.recentFailures }
    var isDegradedNetworkBannerDismissed: Bool { dismissedDegradedBannerGeneration == nodeReplacementGeneration }

    func dismissDegradedNetworkBanner() {
        dismissedDegradedBannerGeneration = nodeReplacementGeneration
    }

    func refreshNetworkDegraded() {
        degradedExpiryWorkItem?.cancel()
        degradedExpiryWorkItem = nil
        guard phase == .online, mode == .fixedNode, !NodeWizard.needsBinding(self) else {
            if networkDegraded { networkDegraded = false }
            return
        }
        let degraded = xray.recentFailures.isHighFrequencyDegraded
        if networkDegraded != degraded { networkDegraded = degraded }
        if degraded, let remaining = xray.degradedTimeRemaining {
            let item = DispatchWorkItem { [weak self] in
                self?.refreshNetworkDegraded()
            }
            degradedExpiryWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining + 0.05, execute: item)
        }
    }

    private func clearNetworkDegraded() {
        degradedExpiryWorkItem?.cancel()
        degradedExpiryWorkItem = nil
        if networkDegraded { networkDegraded = false }
    }

    private func markNodeReplaced() {
        nodeReplacementGeneration &+= 1
        dismissedDegradedBannerGeneration = nil
        clearNetworkDegraded()
    }
    /// Thread-safe registry of active `ProxyProbe` cancellation handles for this account.
    final class ActiveProbeTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [UUID: ProxyProbe.Cancellation] = [:]

        func register(_ token: ProxyProbe.Cancellation) -> UUID {
            let id = UUID()
            lock.withLock { entries[id] = token }
            return id
        }

        func unregister(_ id: UUID) {
            _ = lock.withLock { entries.removeValue(forKey: id) }
        }

        func cancel(_ id: UUID) {
            let token = lock.withLock { entries.removeValue(forKey: id) }
            token?.cancel()
        }

        func cancelAll() {
            let tokens = lock.withLock { () -> [ProxyProbe.Cancellation] in
                let all = Array(entries.values)
                entries.removeAll()
                return all
            }
            for token in tokens { token.cancel() }
        }
    }

    /// Single-shot continuation box so Task cancellation can immediately unblock a VM start wait.
    final class StartContinuationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var settled = false
        private var succeeded = false

        var wasCompletedSuccessfully: Bool { lock.withLock { succeeded } }

        func install(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
            lock.withLock {
                guard !settled else { return false }
                self.continuation = continuation
                return true
            }
        }

        func resume(with result: Result<Void, Error>) {
            let cont: CheckedContinuation<Void, Error>? = lock.withLock {
                guard !settled else { return nil }
                settled = true
                if case .success = result { succeeded = true }
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(with: result)
        }

        func cancel() {
            let cont: CheckedContinuation<Void, Error>? = lock.withLock {
                guard !settled else { return nil }
                settled = true
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(throwing: CancellationError())
        }
    }

    struct StopTarget {
        let id: ObjectIdentifier
        let state: @MainActor () -> VZVirtualMachine.State
        let canStop: @MainActor () -> Bool
        let stop: @MainActor (@escaping @Sendable (Error?) -> Void) -> Void

        init(id: ObjectIdentifier,
             state: @escaping @MainActor () -> VZVirtualMachine.State,
             canStop: @escaping @MainActor () -> Bool,
             stop: @escaping @MainActor (@escaping @Sendable (Error?) -> Void) -> Void) {
            self.id = id
            self.state = state
            self.canStop = canStop
            self.stop = stop
        }

        init(_ machine: VZVirtualMachine) {
            nonisolated(unsafe) let target = machine
            self.id = ObjectIdentifier(machine)
            self.state = { target.state }
            self.canStop = { target.canStop }
            self.stop = { completion in
                target.stop { error in completion(error) }
            }
        }
    }

    nonisolated static let gracefulStopGrace: TimeInterval = 12
    nonisolated static let hardStopRetrySeconds: TimeInterval = 10
    nonisolated static let hardStopRetryLimit: Duration = .seconds(10)
    nonisolated static let quitNetworkDrainLimit: TimeInterval = 2
    nonisolated static let provisioningVMUnstopped = "系统组件准备的虚拟机未能停止，请重启 cchouse"

    private var upstream: UpstreamEndpoint?
    /// Serializes fast Xray child lifecycle (`start` / `stop`); slow exit probes run on `probeQueue`.
    private let netQueue = DispatchQueue(label: "cchouse.net")
    private let probeQueue = DispatchQueue(label: "cchouse.probe", attributes: .concurrent)
    nonisolated let probeTracker = ActiveProbeTracker()
    private var recheckProbeID: UUID?
    private var hasNetworkActivity = false
    private var waitingForStartToStop = false
    private var hardStopInFlight = false
    private var hardStopRetryScheduled = false
    private var hardStopDeadline: ContinuousClock.Instant?
    /// Set when a VM fails to stop within `hardStopRetryLimit` outside App quit. While set, the VM
    /// reference is retained and all disk/lifecycle actions are refused until the VM actually stops
    /// or cchouse quits, preventing double-mounting or mutating a live ext4 disk.
    @Published private(set) var stopWedged = false
    /// Host path changes revoke through this from the network watcher queue.
    nonisolated let hostRevocation: HostRevocationHandle
    // Gateway commands cannot wait behind a potentially slow Xray launch or exit probe.
    private var gatewayQueue: DispatchQueue { hostRevocation.gatewayQueue }
    /// Arming gate for the gateway: closed the instant we enter `.stopping` (see NetGate).
    private let netGate: NetGate
    private var netGeneration: Int { netGate.current }
    @Published private(set) var pendingHostPath: NetworkChangeFilter.Signature?
    /// Why the current host outage or wake verification paused this fixed-node environment.
    @Published private(set) var hostOutageReason: HostOutageReason?
    private var gatewayFlushFailed = false
    private var recheckRequest: UUID?
    private var reconnectBackoff = ReconnectBackoff()
    private var stabilityCheck: Task<Void, Never>?
    /// Proof for a manual retry on the same live VM after a failed node transaction.
    private var bindingRetry: (generation: Int, vm: UUID, config: AccountConfig, secret: ProxySecret)?
    var onBindingRetryConfigChanged: (() -> Void)?
    private var claudeRetry = 0
    private var healthTimer: Timer?
    private var statusTimer: Timer?
    private(set) var readyVM: UUID? {
        didSet { hostRevocation.setActiveVM(readyVM) }
    }
    private var wakeClockSyncTask: Task<Void, Never>?
    private var wakeClockSyncID: UUID?
    static let defaultWakeClockSyncDelays: [Duration] = [.zero, .seconds(1), .seconds(3)]
    #if DEBUG
    var wakeClockSyncDelaysForTesting: [Duration]?
    var guestClockSyncAttemptForTesting: (@MainActor () async -> Bool)?
    #endif
    private var startWaiters: [UUID: [(Result<Void, Error>) -> Void]] = [:]
    var pendingStartCount: Int { readyVM.flatMap { startWaiters[$0]?.count } ?? 0 }
    private var transferShare: (url: URL, readOnly: Bool)?
    private var operationCancel: (() -> Void)?
    private var acceptIPChange = false
    /// Set when the exit IP changed: stay paused until the user explicitly retries.
    private(set) var holdForUser = false
    /// Which gateway callbacks belong to the current upstream (see GatewayArming).
    private var arming = GatewayArming()
    private var armedGeneration: Int?
    private var pluginShareRoot: PluginArtifactStore.ShareRoot?
    private(set) var pluginStoreUnavailable = false
    var pluginDeviceAttached: Bool { pluginShareRoot != nil }
    var pluginAdmissionClosed: Bool { admissionClosed }
    var pluginNetworkPaused: Bool { gatewayFlushFailed || pendingHostPath != nil || holdForUser || reconnectBackoff.attempts > 0 }
    lazy var plugins = AccountPlugins(runtime: self, gate: netGate)
    lazy var desktopApps = AccountDesktopApps(runtime: self)
    @Published var desktopAppProjection = DesktopAppProjection()
    private var desktopMaintenance = false

    var allowsDesktopControl: Bool { vmState == .running && !admissionClosed }

    /// The handshake must also check channel and proxy idleness immediately before redial.
    var allowsDesktopRedial: Bool {
        allowsDesktopControl && lifecycleRefusal == nil && operation == nil && pluginEdit == nil &&
            (shareFence.peer == nil || shareFence.settledRevision == shareFence.revision)
    }

    var desktopNetworkReady: Bool {
        guard vmState == .running, !admissionClosed, !desktopMaintenance,
              activeBootNetworkOverride == nil, !pluginNetworkPaused else { return false }
        return (mode == .hostDirect && bootedMode == .hostDirect) ||
            (mode == .fixedNode && bootedMode == .fixedNode && netConnected && config.proxy?.isPendingBinding == false)
    }

    func desktopNetworkTicket() -> @Sendable () -> Bool {
        if bootedMode == .hostDirect { return { true } }
        let gate = netGate
        let generation = armedGeneration
        return { generation.map(gate.forwardingIsCurrent) == true }
    }
    let guest: GuestChannel
    lazy var terminal = TerminalSession(runtime: self)

    /// Called with OAuth URLs and guest clipboard changes; wired by AppModel.
    var onGuestEvent: ((AccountRuntime, GuestProtocol.Event) -> Void)?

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

    func refreshRestoreMarkers() {
        restorePending = store.isRestorePending(id)
        restoredFolderNames = store.restoredFolderNames(id)
    }

    private func wireGuestReady(for readyVM: UUID) {
        guest.onEvent = { [weak self] e in
            guard let self, self.acceptsReadyVM(readyVM) else { return }
            if case .guiReady = e {
                self.confirmGuestStartup(for: readyVM, desktopReady: true)
            }
            if case .clipboardChanged(let t) = e { self.flushClipboardWaiters(t) }
            if case .imeState(let state) = e { self.applyIMEState(state) }
            self.plugins.receive(e)
            self.onGuestEvent?(self, e)
        }
        guest.onDesktopEvent = { [weak self] event in
            guard let self, self.acceptsReadyVM(readyVM) else { return }
            self.desktopApps.receive(event)
        }
        guest.onDisconnected = { [weak self] in
            // The IBus bridge state belonged to that connection: back to HID until the next guestd reports.
            guard let self, self.acceptsReadyVM(readyVM) else { return }
            self.pingEpoch = UUID()
            self.lastSyncedGuestTimeZone = nil
            self.geoSyncGeneration &+= 1
            self.plugins.disconnected()
            self.desktopApps.disconnected()
            if self.operation?.kind == .exportBackup, self.activeBootNetworkOverride == nil {
                self.cancelActiveOperation()
            }
            self.shareFence.disconnected()
            self.applyIMEState(.inactive)
        }
        guest.onConnected = { [weak self] in
            guard let self, self.acceptsReadyVM(readyVM) else { return }
            self.guestScroll = .unknown
            // A reconnected guestd may be another build: wait for its own ping/ime_state.
            self.applyIMEState(.inactive)
            self.claudeRetry = 0
            self.shareFence.awaitingPing()
            self.syncGuestClock()
            self.syncGuestGeo(force: true)
            self.sendDisplayScale()
            self.sendColorScheme()
            self.refreshClaudeStatus()
            self.pingGuest(for: readyVM, epoch: self.pingEpoch)
        }
    }

    private func pingGuest(for instance: UUID, epoch: UUID) {
        guard acceptsReadyVM(instance), pingEpoch == epoch, guest.isConnected else { return }
        guest.send(.ping, timeout: 3) { [weak self] result in
            guard let self, self.pingEpoch == epoch, self.guest.isConnected else { return }
            if case .success(let body) = result {
                self.confirmGuestPing(for: instance, body: body)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.pingGuest(for: instance, epoch: epoch)
                }
            }
        }
    }

    func confirmGuestPing(for instance: UUID, body: GuestChannel.Body) {
        guard acceptsReadyVM(instance) else { return }
        guestBuild = body["build"]?.string
        plugins.receivePing(body)
        desktopApps.receivePing(body, vm: instance)
        let peer = ShareFenceCoordinator.Peer(body)
        if let prior = lastGuestdBootID, peer.bootID != prior {
            onExternalSessionsRevoked?()
        }
        lastGuestdBootID = peer.bootID
        shareFence.connected(peer)
        confirmGuestStartup(for: instance, desktopReady: body["gui_ready"]?.bool == true)
        if body["ime_bridge"]?.bool == true, !imeState.available {
            var state = imeState
            state.available = true
            applyIMEState(state)
        }
    }

    func ensureGuestBuild() async throws -> String? {
        if let guestBuild { return guestBuild }
        guard guest.isConnected else { return nil }
        let epoch = pingEpoch
        let body = try await guest.sendAsync(.ping, timeout: 8)
        guard guest.isConnected, epoch == pingEpoch else { return nil }
        if let readyVM {
            confirmGuestPing(for: readyVM, body: body)
        } else {
            guestBuild = body["build"]?.string
        }
        return guestBuild
    }

    /// A guestd reply confirms startup even while the desktop is still loading.
    func confirmGuestStartup(for instance: UUID, desktopReady: Bool) {
        guard acceptsReadyVM(instance) else { return }
        if desktopReady {
            guiReady = true
            bootText = nil
        }
        guard guestStartup != .ready else { return }
        guestStartup = .ready
        flushStartWaiters(for: instance, .success(()))
    }

    static func acceptsReadyVM(_ readyVM: UUID, current: UUID?, state: VMState) -> Bool {
        current == readyVM && state == .running
    }

    private func acceptsReadyVM(_ readyVM: UUID) -> Bool {
        Self.acceptsReadyVM(readyVM, current: self.readyVM, state: vmState)
    }

    // MARK: lifecycle

    func beginStartAttempt(instance: UUID = UUID(), mode: NetworkMode, bootLabel: String?,
                           networkOverride: NetworkMode? = nil,
                           resources: VMResourcePlan? = nil,
                           pluginShare: PluginArtifactStore.ShareRoot? = nil, pluginStoreUnavailable: Bool = false,
                           completion: ((Result<Void, Error>) -> Void)?) -> UUID {
        pluginShareRoot = pluginShare
        self.pluginStoreUnavailable = pluginStoreUnavailable
        plugins.beginVM()
        readyVM = instance
        if let completion { startWaiters[instance, default: []].append(completion) }
        bootedMode = mode
        bootedResources = resources
        activeBootNetworkOverride = networkOverride
        guestStartup = .waiting
        guestBuild = nil
        vmState = .starting
        pendingHostPath = nil
        hostOutageReason = nil
        gatewayFlushFailed = false
        netGate.open()
        guiReady = false
        claude = nil
        claudeStatusError = nil
        applyIMEState(.inactive)
        bootText = bootLabel ?? "正在启动 \(config.displayName)…"
        resetReconnectBackoff()
        return instance
    }

    /// The VZ completion publishes power state before the guest channel can answer.
    func didStartMachine(for instance: UUID,
                         timeout: GuestStartupTimeout = .ordinary,
                         consoleSince: Date? = nil,
                         scheduleDeadline: (@escaping @MainActor () -> Void) -> Void = { fire in
                             DispatchQueue.main.asyncAfter(deadline: .now() + 30) { fire() }
                         }, connectGuest: () -> Void) {
        var state = vmState
        guard Self.settleStart(&state, isCurrent: readyVM == instance, succeeded: true) == .run else { return }
        vmState = state
        wireGuestReady(for: instance)
        connectGuest()
        scheduleDeadline { [weak self] in
            guard let self, self.acceptsReadyVM(instance), !self.guiReady else { return }
            // End the desktop overlay on its original deadline even after guestd has answered.
            self.bootText = nil
            guard self.guestStartup == .waiting else { return }
            let console = self.paths.logsDir(self.id).appendingPathComponent("console.log")
            let reason: GuestStartupTimeout = Self.consoleShowsFilesystemDamage(console, since: consoleSince) ? .filesystemDamaged : timeout
            self.guestStartup = .timedOut(reason)
            self.flushStartWaiters(for: instance, .failure(reason))
        }
    }

    enum SystemUpgradeSkip: Equatable, Sendable {
        case modified
        case failed
    }

    private enum UpgradeRetryLock: Equatable {
        /// Category 2 (`Outcome.guestSpace` / exit 73): allow one ordinary boot to free guest
        /// disk space, then clear once that ordinary VM stops.
        case skipNextOrdinaryBoot(target: String, ordinaryBootActive: Bool)
        /// Category 3 (`Outcome.modified` or deterministic failure): locked for this app run.
        case lockedForSession(target: String)
    }

    var upgradeManifest: () -> RuntimeManifest? = { nil }
    var prepareUpgradePackages: (AccountUpgrade) async throws -> Bool = { _ in false }
    #if DEBUG
    var runUpgradeForTesting: ((@escaping @Sendable (String) -> Void) async throws -> ProvisioningResult)?
    #endif
    @Published private(set) var systemUpgradeSkip: SystemUpgradeSkip?
    @Published private(set) var upgradeModifiedPaths: [String] = []
    private var upgradeTask: Task<Void, Never>? {
        didSet { objectWillChange.send() }
    }
    var isUpgrading: Bool { upgradeTask != nil }
    private var upgradeWaiters: [(Result<Void, Error>) -> Void] = []
    private var upgradeRetryLock: UpgradeRetryLock?

    /// True when this account's system components can be upgraded automatically (ignoring any session skip).
    var isUpgradeEligibleIgnoringSkip: Bool {
        guard let manifest = upgradeManifest(),
              config.needsSystemUpgrade(to: manifest.diskID),
              !restorePending else { return false }
        return AccountUpgrade.supports(manifest)
    }

    /// True when this account's system components can be upgraded automatically on start/restart.
    var canAutoUpgradeSystem: Bool {
        systemUpgradeSkip == nil && isUpgradeEligibleIgnoringSkip
    }

    func clearUpgradeSkipForRetry() {
        systemUpgradeSkip = nil
        upgradeRetryLock = nil
        upgradeModifiedPaths = []
    }

    /// Exact 1-based path list forwarded from `AccountUpgrade.managedUpgradePaths`.
    nonisolated static var managedUpgradePaths: [String] { AccountUpgrade.managedUpgradePaths }

    nonisolated static func modifiedUpgradePaths(from steps: [String]) -> [String] {
        AccountUpgrade.modifiedUpgradePaths(from: steps)
    }

    private func isUpgradeLocked(for target: String) -> Bool {
        switch upgradeRetryLock {
        case .skipNextOrdinaryBoot(let locked, _), .lockedForSession(let locked):
            return locked == target
        case nil:
            return false
        }
    }

    /// A maintenance VM that is already claimed as unstopped cannot be joined, even before its
    /// `runOffline` call returns and the upgrade task marks the account wedged.
    var canJoinUpgrade: Bool {
        !admissionClosed && !stopWedged && upgradeTask != nil && vmState == .starting &&
            !MediaOccupancy.shared.occupies(paths.accountDir(id))
    }
    var operationStatus: String? {
        if upgradeTask != nil { return vmState == .stopping ? "正在关机…" : "正在启动…" }
        return operation?.kind.status
    }

    /// Independent of base image provisioning: requires only a supported bundled manifest.
    /// Verify or fetch the delta before opening a journal or giving maintenance access to the disk.
    /// Pre-boot failures remain retryable; guest disk shortages allow one ordinary
    /// boot before retrying; deterministic skips or crashes lock for this app run.
    private func beginUpgradeIfReady(displayPixels: CGSize?, bootLabel: String?,
                                     bootPurpose: VMBootPurpose,
                                     completion: ((Result<Void, Error>) -> Void)?) -> Bool {
        guard let manifest = upgradeManifest(), !isUpgradeLocked(for: manifest.diskID),
              config.needsSystemUpgrade(to: manifest.diskID), !restorePending,
              (try? DesktopAppRegistration.read(in: paths.accountDir(id), root: paths.root)?.pending == nil) == true else { return false }
        let upgrade = AccountUpgrade(manifest: manifest, paths: paths, id: id)
        guard upgrade.supported, let owner = beginOperation(.desktopApps) else { return false }
        if upgradeRetryLock != nil {
            upgradeRetryLock = nil
            systemUpgradeSkip = nil
        }
        upgradeModifiedPaths = []
        if let completion { upgradeWaiters.append(completion) }
        bootText = "正在启动…"
        vmState = .starting
        let task = Task { [self] in
            var failure: Error?
            var paused = false
            var modified = false
            var beganTransaction = false
            var maintenanceStarted = false
            do {
                try Task.checkCancellation()
                try upgrade.checkSpace()
                if try await prepareUpgradePackages(upgrade) {
                    try Task.checkCancellation()
                    guard operation == owner else { throw CancellationError() }
                    try upgrade.checkSpace()
                    beganTransaction = true
                    let directory = try store.beginUpgrade(owner, target: manifest.diskID)
                    try await runUpgrade(upgrade, in: directory, owner: owner) {
                        maintenanceStarted = true
                    }
                    try Task.checkCancellation()
                    guard operation == owner else { throw CancellationError() }
                    try store.commitUpgrade(owner, target: manifest.diskID)
                } else {
                    paused = true
                }
            } catch AccountUpgrade.Outcome.modified {
                // An unknown default is a skip, never a successful upgrade.
                modified = true
            } catch {
                failure = error
            }
            // runOffline awaits terminal VZ state, bounded. A stop it could not confirm leaves the
            // maintenance VM claimed: keep the disk, the journal and (outside quit) the permit.
            if MediaOccupancy.shared.occupies(paths.accountDir(id)) {
                holdUnstoppedUpgrade(owner: owner, target: manifest.diskID)
                return
            }
            // During quit the store is sealed; launch recovery owns the journal.
            if operation == owner {
                do {
                    if let settled = try store.recoverAccount(id, owner: owner) { config = settled }
                } catch { failure = error }
                desktopApps.refreshRegistration()
            }
            let waiters = upgradeWaiters
            upgradeWaiters.removeAll()
            let complete: (Result<Void, Error>) -> Void = { result in waiters.forEach { $0(result) } }
            upgradeTask = nil
            vmState = .stopped
            bootText = nil
            finishOperation(owner)
            if Task.isCancelled || admissionClosed {
                if maintenanceStarted {
                    upgradeRetryLock = .lockedForSession(target: manifest.diskID)
                }
                complete(.failure(CancellationError()))
            } else if store.transactionPending(id) {
                upgradeRetryLock = .lockedForSession(target: manifest.diskID)
                systemUpgradeSkip = .failed
                let error = AccountStore.StoreError.transactionPending(id)
                lastError = error.description
                complete(.failure(error))
            } else if let failure {
                switch failure {
                case AccountUpgrade.Outcome.guestSpace:
                    upgradeRetryLock = .skipNextOrdinaryBoot(target: manifest.diskID, ordinaryBootActive: false)
                    systemUpgradeSkip = nil
                case ComponentDownloader.Failure.insufficientDiskSpace:
                    break
                default:
                    if beganTransaction {
                        upgradeRetryLock = .lockedForSession(target: manifest.diskID)
                        systemUpgradeSkip = .failed
                    }
                }
                let message = AccountUpgrade.failureMessage(failure)
                lastError = message
                complete(.failure(RuntimeError(message)))
            } else if modified {
                upgradeRetryLock = .lockedForSession(target: manifest.diskID)
                systemUpgradeSkip = .modified
                startImpl(displayPixels: displayPixels, bootText: bootLabel, owner: nil,
                          bootNetworkOverride: nil, desktopMaintenance: false,
                          bootPurpose: bootPurpose, skipUpgrade: true, completion: complete)
            } else if paused {
                // Category 1: a paused cache miss boots normally now and stays eligible next start.
                startImpl(displayPixels: displayPixels, bootText: bootLabel, owner: nil,
                          bootNetworkOverride: nil, desktopMaintenance: false,
                          bootPurpose: bootPurpose, skipUpgrade: true, completion: complete)
            } else {
                upgradeRetryLock = nil
                systemUpgradeSkip = nil
                upgradeModifiedPaths = []
                startImpl(displayPixels: displayPixels, bootText: bootLabel, owner: nil,
                          bootNetworkOverride: nil, desktopMaintenance: false,
                          bootPurpose: bootPurpose, skipUpgrade: true, completion: complete)
            }
        }
        upgradeTask = task
        registerOperationCancel { task.cancel() }
        return true
    }

    /// Fails every joined start once and waits, independently of any task, for VZ to confirm the
    /// maintenance VM stopped. Only a late stop seen while writes stay open and this operation still
    /// owns the account may recover; otherwise the journal waits for the next launch.
    private func holdUnstoppedUpgrade(owner: OperationPermit, target: String) {
        let waiters = upgradeWaiters
        upgradeWaiters.removeAll()
        upgradeTask = nil
        stopWedged = true
        vmState = .stopping
        bootText = nil
        upgradeRetryLock = .lockedForSession(target: target)
        systemUpgradeSkip = .failed
        let error = RuntimeError("环境未能停止，请重启 cchouse")
        lastError = error.description
        let result: Error = Task.isCancelled || admissionClosed ? CancellationError() : error
        MediaOccupancy.shared.whenReleased(paths.accountDir(id)) { [weak self] in
            guard let self, self.stopWedged, self.vm == nil, self.operation == owner,
                  !self.admissionClosed, self.store.accountWritesOpen else { return }
            do {
                if let settled = try self.store.recoverAccount(self.id, owner: owner) { self.config = settled }
                self.lastError = nil
            } catch {
                self.lastError = UserErrorFormatter.message(error)
            }
            self.desktopApps.refreshRegistration()
            self.stopWedged = false
            self.vmState = .stopped
            self.finishOperation(owner)
        }
        waiters.forEach { $0(.failure(result)) }
    }

    var preparationBlocksStart: () -> Bool = { false }
    /// Returns true when background base provisioning must yield and release its VM before
    /// this account boots. Wired by `AppModel`.
    var needsYieldBeforeStartVM: () -> Bool = { false }
    /// Cancels unfinished background provisioning and waits until its VM is released.
    /// False means the provisioning VM still holds its media: the start is refused.
    var yieldBeforeStartVM: () async -> Bool = { true }

    private struct PendingStartYield {
        let id: UUID
        let bootNetworkOverride: NetworkMode?
        var bootPurpose: VMBootPurpose
        let skipUpgrade: Bool
        let task: Task<Void, Never>
        var waiters: [(Result<Void, Error>) -> Void]
    }
    private var pendingStartYield: PendingStartYield?

    private func cancelPendingStartYield(error: Error) {
        guard let pending = pendingStartYield else { return }
        pendingStartYield = nil
        pending.task.cancel()
        if vm == nil && vmState == .starting {
            vmState = .stopped
            bootText = nil
        }
        pending.waiters.forEach { $0(.failure(error)) }
    }

    #if DEBUG
    func setVMStateForTesting(_ newState: VMState) { vmState = newState }
    #endif

    /// Boots the VM (idempotent). `completion` reports the first guestd confirmation or a startup error.
    func start(displayPixels: CGSize? = nil, bootText bootLabel: String? = nil,
               owner: OperationPermit? = nil, bootNetworkOverride: NetworkMode? = nil,
               desktopMaintenance: Bool = false,
               bootPurpose: VMBootPurpose = .standard,
               completion: ((Result<Void, Error>) -> Void)? = nil) {
        startImpl(displayPixels: displayPixels, bootText: bootLabel, owner: owner,
                  bootNetworkOverride: bootNetworkOverride, desktopMaintenance: desktopMaintenance,
                  bootPurpose: bootPurpose, skipUpgrade: false, completion: completion)
    }

    private func startImpl(displayPixels: CGSize?, bootText bootLabel: String?,
                           owner: OperationPermit?, bootNetworkOverride: NetworkMode?,
                           desktopMaintenance: Bool,
                           bootPurpose: VMBootPurpose,
                           skipUpgrade: Bool,
                           completion: ((Result<Void, Error>) -> Void)?) {
        dispatchPrecondition(condition: .onQueue(.main))
        if desktopMaintenance, owner?.kind != .desktopApps || owner != operation || bootNetworkOverride != .offline {
            completion?(.failure(DesktopAppError.busy))
            return
        }
        if owner == nil, bootNetworkOverride == nil, !desktopMaintenance, canJoinUpgrade {
            if let completion { upgradeWaiters.append(completion) }
            return
        }
        if preparationBlocksStart() {
            completion?(.failure(RuntimeError("正在准备，请稍候")))
            return
        }
        if let refusal = lifecycleRefusal(for: owner) {
            completion?(.failure(RuntimeError(refusal)))
            return
        }
        if let pending = pendingStartYield {
            if let bootNetworkOverride, pending.bootNetworkOverride != bootNetworkOverride {
                completion?(.failure(RuntimeError("环境当前运行模式与所需模式不一致")))
                return
            }
            if bootPurpose == .desktopApp { pendingStartYield?.bootPurpose = .desktopApp }
            if let completion { pendingStartYield?.waiters.append(completion) }
            return
        }
        if vmState == .starting || vmState == .running, let readyVM {
            if let bootNetworkOverride, bootedMode != bootNetworkOverride {
                completion?(.failure(RuntimeError("环境当前运行模式与所需模式不一致")))
                return
            }
            if bootPurpose == .desktopApp {
                let sufficient = bootedResources?.satisfies(.desktopApp) ?? (desktopAppProjection.admission != .memoryRequired)
                if !sufficient {
                    completion?(.failure(VMResourceError.restartRequiredForDesktop))
                    return
                }
            }
            if vmState == .running && guestStartup == .ready { completion?(.success(())) }
            else if let error = guestStartupTimeout { completion?(.failure(error)) }
            else if let completion { startWaiters[readyVM, default: []].append(completion) }
            return
        }
        guard vmState == .stopped, vm == nil else {
            completion?(.failure(RuntimeError("请等待环境停止")))
            return
        }
        if pluginEdit != nil {
            completion?(.failure(RuntimeError(AccountTxn.Kind.configurePlugin.status)))
            return
        }
        if needsYieldBeforeStartVM() {
            lastError = nil
            bootText = bootLabel ?? "正在启动…"
            vmState = .starting
            let yieldID = UUID()
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                let released = await self.yieldBeforeStartVM()
                guard !Task.isCancelled, let pending = self.pendingStartYield, pending.id == yieldID else { return }
                self.pendingStartYield = nil
                self.vmState = .stopped
                self.bootText = nil
                let waiters = pending.waiters
                let fanout: (Result<Void, Error>) -> Void = { result in
                    waiters.forEach { $0(result) }
                }
                if !released {
                    fanout(.failure(RuntimeError(Self.provisioningVMUnstopped)))
                    return
                }
                if let refusal = self.lifecycleRefusal(for: owner) {
                    fanout(.failure(RuntimeError(refusal)))
                    return
                }
                self.startImpl(displayPixels: displayPixels, bootText: bootLabel, owner: owner,
                               bootNetworkOverride: bootNetworkOverride, desktopMaintenance: desktopMaintenance,
                               bootPurpose: pending.bootPurpose, skipUpgrade: pending.skipUpgrade,
                               completion: fanout)
            }
            pendingStartYield = PendingStartYield(id: yieldID, bootNetworkOverride: bootNetworkOverride,
                                                  bootPurpose: bootPurpose, skipUpgrade: skipUpgrade,
                                                  task: task, waiters: completion.map { [$0] } ?? [])
            return
        }
        lastError = nil
        do {
            config = try store.load(id)
            if !skipUpgrade, owner == nil, bootNetworkOverride == nil, !desktopMaintenance,
               beginUpgradeIfReady(displayPixels: displayPixels, bootLabel: bootLabel, bootPurpose: bootPurpose, completion: completion) { return }
            if hostMemoryPressure() == .critical {
                throw VMResourceError.criticalMemoryPressure
            }
            let directory = paths.accountDir(id)
            let media = try? DesktopDiskIdentity(disk: paths.disk(id))
            var registration = try? DesktopAppRegistration.read(in: directory, root: paths.root)
            let effectivePurpose = VMResourcePlan.effectivePurpose(
                requested: bootPurpose,
                desktopMaintenance: desktopMaintenance,
                bootNetworkOverride: bootNetworkOverride,
                registration: registration,
                disk: media
            )
            let resourcePlan = try VMResourcePlan.resolve(config: config, purpose: effectivePurpose, limits: vmResourceLimits())
            #if DEBUG
            if let hook = onStartVMForTesting, hook(resourcePlan, effectivePurpose, completion) {
                return
            }
            #endif
            let guestBinDir = try GuestBinStore.bundled(in: paths)?.prepareGuestBin()
            let mode = bootNetworkOverride ?? config.network
            var secret: ProxySecret?
            if mode == .fixedNode {
                if config.proxy?.isPendingBinding == true {
                    throw RuntimeError("该环境尚未绑定网络，请先点击「绑定网络」")
                }
                guard let s = try store.secrets.load(id) else { throw RuntimeError("没有找到该环境的代理信息（\(store.secrets.kind.label)），请点击「更换」重新设置网络") }
                secret = s
            }
            try FileManager.default.createDirectory(at: paths.logsDir(id), withIntermediateDirectories: true)
            // A stable per-account machine identity; configs written without one get it on first boot.
            if Data(base64Encoded: config.machineIdB64).flatMap(VZGenericMachineIdentifier.init(dataRepresentation:)) == nil {
                var updated = config
                updated.machineIdB64 = VZGenericMachineIdentifier().dataRepresentation.base64EncodedString()
                config = try store.save(updated, owner: owner)
            }
            // fixed_node and offline: the paused gateway is the only NIC (offline simply never arms it).
            let instance = UUID()
            let gw: Gateway? = mode == .hostDirect || desktopMaintenance ? nil : try makeGateway(for: instance)
            var desktopPermit: OperationPermit?
            if !desktopMaintenance, bootNetworkOverride == nil, config.desktopDiskID.map(PluginRules.validDigest) == true,
               VMFactory.attachesDesktop(config: config, mode: mode), let media,
               (try? DesktopArtifactStore.prepareShare(in: paths)) != nil {
                desktopPermit = owner ?? store.reserve(.desktopApps, for: id)
                if desktopPermit != nil {
                    registration = try? DesktopAppRegistration.admitDevice(in: directory, root: paths.root, disk: media)
                    desktopApps.refreshRegistration(notify: false)
                }
            }
            defer {
                if let desktopPermit, desktopPermit != owner { store.release(desktopPermit) }
            }
            // VMFactory truncates console.log; an older modification time means it kept a previous boot's log.
            let consoleSince = Date()
            let matchedRegistration = registration?.disk == media ? registration : nil
            let built = try VMFactory.make(.init(config: config, paths: paths, network: mode, gatewayFD: gw?.guestFD,
                                                 displayPixels: displayPixels ?? DisplayMetrics.initialPixels(screen: vmView?.window?.screen),
                                                 consoleLog: paths.logsDir(id).appendingPathComponent("console.log"),
                                                 guestBinDir: guestBinDir,
                                                 desktopDeviceAuthorized: desktopPermit != nil && matchedRegistration?.neverAdmitted == false,
                                                 desktopMaintenance: desktopMaintenance,
                                                 colorScheme: colorScheme,
                                                 resourcePlan: resourcePlan))
            noteFolderRejections(built.rejected)
            folderPins = built.namedPins
            let machine = VZVirtualMachine(configuration: built.config)
            machine.delegate = self
            gateway = gw
            vm = machine
            self.desktopMaintenance = desktopMaintenance
            desktopApps.beginVM(instance, disk: built.desktopDisk == media ? media : nil, registration: matchedRegistration,
                                share: built.desktopShareRoot, metadata: built.desktopMetadata,
                                cpus: built.desktopCPUCount, memoryMiB: built.desktopMemoryMiB)
            let actualResources = VMResourcePlan(cpus: built.desktopCPUCount, memoryMiB: Int(built.desktopMemoryMiB))
            let readyVM = beginStartAttempt(instance: instance, mode: mode, bootLabel: bootLabel,
                                            networkOverride: bootNetworkOverride,
                                            resources: actualResources,
                                            pluginShare: built.pluginShareRoot,
                                            pluginStoreUnavailable: built.pluginDeviceUnavailableReason != nil,
                                            completion: completion)
            if let secret { connectNetwork(secret: secret, userInitiated: false) }
            machine.start { [weak self] r in
                // In particular a host_direct VM can finish starting after a fixed_node upgrade
                // closed its lifecycle. Only its original .starting state may publish readiness.
                let succeeded: Bool
                if case .success = r { succeeded = true } else { succeeded = false }
                let action = Self.startDisposition(isCurrent: self?.vm === machine,
                                                   state: self?.vmState ?? .stopped, succeeded: succeeded)
                switch action {
                case .run:
                    guard let self else { return }
                    let timeout: GuestStartupTimeout = owner?.kind == .bind ? .boundFixedNode : .ordinary
                    self.didStartMachine(for: readyVM, timeout: timeout, consoleSince: consoleSince) {
                        if !desktopMaintenance { self.recheckMountedFolders() }
                        self.guest.attach(to: machine)
                        self.startTimers()
                    }
                case .finishStop:
                    self?.waitingForStartToStop = false
                    self?.finishStopping(machine)
                case .startFailed:
                    if case .failure(let e) = r { self?.teardown(error: UserErrorFormatter.message(e)) }
                case .stopDetached:
                    if machine.canStop { machine.stop { _ in } }
                case .discard:
                    break
                }
            }
        } catch {
            teardown(error: UserErrorFormatter.message(error))
            completion?(.failure(error))
        }
    }

    /// Graceful ACPI shutdown, then hard stop after a grace period.
    /// `completion` fires once the VM is really torn down (also when called again while already stopping).
    /// An active account operation owns the stop unless App quit forces it.
    @discardableResult
    func stop(force: Bool = false, immediate: Bool = false, owner: OperationPermit? = nil,
              completion: (() -> Void)? = nil) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        // Until VZ confirms the stop, even a forced stop keeps the permit and the disk claim. Only
        // quit proceeds: its write permits are already revoked and the claim outlives teardown.
        if stopWedged, !admissionClosed { return false }
        if let upgradeTask {
            guard force || owner == operation else { return false }
            upgradeTask.cancel()
            vmState = .stopping
            if let completion { Task { await upgradeTask.value; completion() } }
            return true
        }
        if force {
            // Outside quit a forced stop still waits for VZ before the permit is released.
            if !admissionClosed, hasLiveStopTarget,
               vmState == .running || vmState == .starting || vmState == .stopping {
                permitReleaseAwaitsStop = true
            }
            plugins.networkChanged(generation: nil)
            cancelActiveOperation()
            if let operation { finishOperation(operation) }
            if let pluginEdit { finishPluginEdit(pluginEdit.permit) }
            isBindingFixedNode = false
        } else if owner != operation || pluginEdit != nil {
            return false
        }
        onExternalSessionsRevoked?()
        if pendingStartYield != nil {
            cancelPendingStartYield(error: RuntimeError("环境已停止"))
            completion?()
            return true
        }
        if vmState == .stopping {
            if stopWedged {
                if admissionClosed {
                    if let completion { stopWaiters.append(completion) }
                    teardown(error: nil)
                    return true
                }
                // Outside quit, a wedged VM cannot stop again until VZ confirms stop or the app
                // restarts. Reject without invoking `completion`, matching every other `return false`
                // path so callers handle `!accepted` once and `stopWaiters` never leaks a waiter.
                return false
            }
            if let completion { stopWaiters.append(completion) }
            if immediate, !waitingForStartToStop {
                if let machine = vm {
                    finishStopping(machine)
                } else {
                    #if DEBUG
                    if let target = stopTargetForTesting {
                        finishStoppingTarget(target)
                    }
                    #endif
                }
            }
            return true
        }
        #if DEBUG
        if vm == nil, let target = stopTargetForTesting {
            var next = vmState
            guard let disposition = Self.beginStopping(&next) else { completion?(); return true }
            if let completion { stopWaiters.append(completion) }
            plugins.proxy.closeAll()
            vmState = next
            shareFence.stopped()
            netGate.close()
            cancelAllProbes()
            pauseNetwork()
            terminal.close()
            if disposition == .waitForStart {
                waitingForStartToStop = true
                return true
            }
            if immediate {
                finishStoppingTarget(target)
                return true
            }
            let grace = stopGraceForTesting ?? Self.gracefulStopGrace
            DispatchQueue.main.asyncAfter(deadline: .now() + grace) { [weak self] in
                self?.finishStoppingTarget(target)
            }
            return true
        }
        if vm == nil, vmState == .running || vmState == .starting, let onStopForTesting {
            vmState = .stopping
            onStopForTesting { [weak self] in
                self?.teardown(error: nil)
                completion?()
            }
            return true
        }
        #endif
        var next = vmState
        guard let machine = vm, let disposition = Self.beginStopping(&next) else { completion?(); return true }
        if let completion { stopWaiters.append(completion) }
        plugins.proxy.closeAll()
        vmState = next
        shareFence.stopped()
        // Close admission, then wait for the ordered pause to revoke any command already admitted.
        // Nothing re-arms during the grace period.
        netGate.close()
        cancelAllProbes()
        pauseNetwork()
        terminal.close()
        // VZ cannot stop a machine during its start operation. The start callback above owns its
        // cancellation and retains the instance until it can stop or has failed to start.
        if disposition == .waitForStart {
            waitingForStartToStop = true
            return true
        }
        if immediate {
            finishStopping(machine)
            return true
        }
        if machine.canRequestStop {
            try? machine.requestStop()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.gracefulStopGrace) { [weak self] in
            self?.finishStopping(machine)
        }
        return true
    }

    private func isCurrentStopTarget(_ target: StopTarget) -> Bool {
        if vm.map(ObjectIdentifier.init) == target.id { return true }
        #if DEBUG
        if let testTarget = stopTargetForTesting, testTarget.id == target.id { return true }
        #endif
        return false
    }

    private var effectiveHardStopRetryLimit: Duration {
        #if DEBUG
        if let override = hardStopRetryLimitForTesting { return override }
        #endif
        return Self.hardStopRetryLimit
    }

    private var effectiveHardStopRetryInterval: TimeInterval {
        #if DEBUG
        if let override = hardStopRetryIntervalForTesting { return override }
        #endif
        return 1
    }

    private static func timeInterval(for duration: Duration) -> TimeInterval {
        let c = duration.components
        return TimeInterval(c.seconds) + TimeInterval(c.attoseconds) / 1e18
    }

    private func finishStopping(_ machine: VZVirtualMachine) {
        finishStoppingTarget(StopTarget(machine))
    }

    private func finishStoppingTarget(_ target: StopTarget) {
        guard isCurrentStopTarget(target), vmState == .stopping, !stopWedged else { return }
        switch target.state() {
        case .stopped, .error:
            teardown(error: nil)
        default:
            let now = ContinuousClock.now
            if let deadline = hardStopDeadline, now >= deadline {
                handleHardStopTimeout(for: target)
                return
            }
            if hardStopDeadline == nil {
                let limit = effectiveHardStopRetryLimit
                let deadline = now.advanced(by: limit)
                hardStopDeadline = deadline
                // One-shot watchdog guarantees convergence even if `target.stop` never invokes its callback.
                let delay = max(0, Self.timeInterval(for: limit))
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.vmState == .stopping, self.isCurrentStopTarget(target),
                          self.hardStopDeadline == deadline, !self.stopWedged else { return }
                    self.handleHardStopTimeout(for: target)
                }
            }
            if hardStopInFlight { return }
            if target.canStop() {
                hardStopInFlight = true
                target.stop { [weak self] error in
                    let failed = error != nil
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isCurrentStopTarget(target), self.vmState == .stopping else { return }
                            self.hardStopInFlight = false
                            if self.stopWedged {
                                if !failed && (target.state() == .stopped || target.state() == .error) {
                                    self.teardown(error: nil)
                                }
                                return
                            }
                            if !failed && (target.state() == .stopped || target.state() == .error) {
                                self.teardown(error: nil)
                            } else {
                                self.retryStoppingTarget(target)
                            }
                        }
                    }
                }
            } else {
                retryStoppingTarget(target)
            }
        }
    }

    private func retryStoppingTarget(_ target: StopTarget) {
        guard !stopWedged else { return }
        if let deadline = hardStopDeadline, ContinuousClock.now >= deadline {
            handleHardStopTimeout(for: target)
            return
        }
        guard !hardStopRetryScheduled else { return }
        hardStopRetryScheduled = true
        let delay = effectiveHardStopRetryInterval
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.hardStopRetryScheduled = false
            self.finishStoppingTarget(target)
        }
    }

    private var hasLiveStopTarget: Bool {
        if vm != nil { return true }
        #if DEBUG
        if stopTargetForTesting != nil { return true }
        #endif
        return false
    }

    /// Binds the unstopped instance, its delegate, the account media and the owning permit. A
    /// terminal state seen by any route, including the poll alone, tears this VM down once.
    private func holdUnstopped(_ target: StopTarget) {
        var retained: [AnyObject] = [self]
        if let vm { retained.append(vm) }
        MediaOccupancy.shared.hold(instance: target.id, media: [paths.accountDir(id)], permit: stopClaimOwner,
                                   retaining: retained, isTerminal: {
            let state = target.state()
            return state == .stopped || state == .error
        }, onSettle: { [weak self] in
            guard let self, self.isCurrentStopTarget(target), self.vmState == .stopping else { return }
            self.teardown(error: nil)
        })
    }

    /// Owner identity recorded on a stop claim. Quit revokes permits before a pending stop can time
    /// out, so it falls back to the read-only snapshot taken when admission closed.
    private var stopClaimOwner: OperationPermit? {
        operation ?? pluginEdit?.permit ?? pluginPermitAfterStop ?? exitOwnerSnapshot
    }
    /// Identity only: never released, reserved or used for writes.
    private var exitOwnerSnapshot: OperationPermit?

    private func handleHardStopTimeout(for target: StopTarget) {
        guard isCurrentStopTarget(target), vmState == .stopping, !stopWedged else { return }
        holdUnstopped(target)
        if admissionClosed {
            NSLog("cchouse: VM hard stop timed out during quit for \(id.rawValue); forcing teardown")
            teardown(error: nil)
            return
        }
        // Outside quit, VZ may still hold the writable ext4 disk open. Never mark `.stopped` or
        // clear `vm`; fail into a blocked wedged state so start/reset/delete/restart are refused
        // until VZ confirms stop or cchouse restarts.
        NSLog("cchouse: VM hard stop timed out for \(id.rawValue); blocking lifecycle until restart")
        stopWedged = true
        hardStopRetryScheduled = false
        lastError = "环境未能停止，请重启 cchouse"
        // A start still waiting for guestd would otherwise hang until a terminal state that may never
        // come. Fail it once here; the late teardown finds no waiter left for this instance.
        if let readyVM { flushStartWaiters(for: readyVM, .failure(RuntimeError("环境未能停止，请重启 cchouse"))) }
        let waiters = stopWaiters
        stopWaiters.removeAll()
        waiters.forEach { $0() }
    }
    /// Callers of `stop` waiting for the teardown of the current VM.
    private var stopWaiters: [() -> Void] = []

    typealias OperationKind = AccountTxn.Kind
    typealias OperationPermit = AccountTxn.Permit

    @Published private(set) var operation: OperationPermit?
    @Published private var pluginEdit: (id: String, permit: OperationPermit)?
    var pluginBeingEdited: String? { pluginEdit?.id }
    private var admissionClosed = false { didSet { publishHostRevocation() } }
    var isAdmissionClosed: Bool { admissionClosed }

    func closeAdmission() {
        admissionClosed = true
        exitOwnerSnapshot = stopClaimOwner
        // account-txn: quit revokes every write permit now, including one held for an unconfirmed stop.
        permitReleaseAwaitsStop = false
        releaseAfterStop = nil
        if let held = pluginPermitAfterStop { store.release(held) }
        pluginPermitAfterStop = nil
        cancelWakeClockSync()
        cancelPendingStartYield(error: RuntimeError("cchouse 正在退出"))
        plugins.configurationChanged()
        desktopApps.permissionChanged()
        onExternalSessionsRevoked?()
        cancelActiveOperation()
        if let operation { finishOperation(operation) }
        if let pluginEdit { finishPluginEdit(pluginEdit.permit) }
        netGate.close()
        cancelAllProbes()
        pauseNetwork()
        guest.setInteractionsAllowed(false)
        terminal.close()
        applyIMEState(.inactive)
        vmView?.setGuestMachine(nil)
    }

    private func runUpgrade(_ plan: AccountUpgrade, in directory: URL, owner: OperationPermit,
                            onMaintenanceBoot: () -> Void) async throws {
        let log = AccountUpgrade.Log()
        let recordedSteps = OSAllocatedUnfairLock(initialState: [String]())
        var result: ProvisioningResult?
        defer { log.save(paths: paths, id: id, result: result) }
        let step: @Sendable (String) -> Void = { name in
            log.record(name)
            recordedSteps.withLock { if $0.count < 96 { $0.append(name) } }
        }
        func boot() async throws -> ProvisioningResult {
            #if DEBUG
            if let runUpgradeForTesting {
                onMaintenanceBoot()
                return try await runUpgradeForTesting(step)
            }
            #endif
            let upgrade = try await plan.stage(in: directory)
            try Task.checkCancellation()
            try plan.checkSpace()
            guard owner == operation, !admissionClosed, vm == nil, vmState == .starting else { throw CancellationError() }
            let source = try store.upgradeConfig(owner)
            let built = try VMFactory.make(.init(config: source, paths: paths, network: .offline,
                                                 displayPixels: CGSize(width: 1280, height: 800),
                                                 consoleLog: paths.logsDir(id).appendingPathComponent("console.log"),
                                                 guestBinDir: upgrade.bin, desktopMaintenance: true, upgrade: upgrade))
            onMaintenanceBoot()
            return try await ProvisioningVM().runOffline(built.config, pipe: upgrade.pipe,
                                                         media: [paths.accountDir(id), directory],
                                                         permit: owner, onStep: step)
        }
        let outcome = try await boot()
        result = outcome
        if outcome.didShutDownCleanly, !outcome.sawCompletionMarker {
            if outcome.scriptExitCode == 78 {
                upgradeModifiedPaths = Self.modifiedUpgradePaths(from: recordedSteps.withLock { $0 })
                throw AccountUpgrade.Outcome.modified
            }
            if outcome.scriptExitCode == 73, let gb = log.shortfall { throw AccountUpgrade.Outcome.guestSpace(gb) }
        }
        guard outcome.succeeded else { throw ProvisioningError.invalidComponents }
    }

    func startDesktopMaintenance(owner: OperationPermit) async throws {
        try Task.checkCancellation()
        try requireStopped(owner)
        let box = StartContinuationBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard box.install(continuation) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                start(bootText: "正在离线卸载桌面应用…", owner: owner, bootNetworkOverride: .offline,
                      desktopMaintenance: true) { result in
                    box.resume(with: result)
                }
            }
        } onCancel: {
            box.cancel()
            Task { @MainActor [weak self] in
                guard let self, !box.wasCompletedSuccessfully else { return }
                self.stop(owner: owner)
            }
        }
    }

    func registerOperationCancel(_ cancel: (() -> Void)?) {
        operationCancel = cancel
    }

    private func cancelActiveOperation() {
        let cancel = operationCancel
        operationCancel = nil
        cancel?()
    }

    var isResetting: Bool { operation?.kind == .reset }

    func beginOperation(_ kind: OperationKind) -> OperationPermit? {
        guard kind != .configurePlugin, lifecycleRefusal == nil else { return nil }
        guard let permit = store.reserve(kind, for: id) else { return nil }
        operation = permit
        plugins.permissionChanged()
        desktopApps.permissionChanged()
        // A live gateway binding changes network admission only. NAT must stop below.
        if kind != .desktopApps && (kind != .bind || vmState != .running || bootedMode == .hostDirect) {
            onExternalSessionsRevoked?()
        }
        return permit
    }

    /// Share the store's write exclusion with lifecycle operations, while gating only the edited
    /// extension. An extension edit leaves VM, terminal, browser and SSH admission alone.
    func beginPluginEdit(_ id: String) -> OperationPermit? {
        guard !admissionClosed, !stopWedged, vmState != .stopping, pluginPermitAfterStop == nil,
              !MediaOccupancy.shared.occupies(paths.accountDir(self.id)),
              let permit = store.reserve(.configurePlugin, for: self.id) else { return nil }
        pluginEdit = (id, permit)
        plugins.pluginEditBegan()
        return permit
    }

    /// Ends the edit logically at once. Outside quit, while VZ has not confirmed a stop, the store
    /// reservation stays held so no new edit can write settings or credentials until teardown.
    func finishPluginEdit(_ permit: OperationPermit) {
        guard pluginEdit?.permit == permit else { return }
        pluginEdit = nil
        if !admissionClosed, stopWedged || vmState == .stopping || permitReleaseAwaitsStop {
            pluginPermitAfterStop = permit
        } else {
            store.release(permit)
        }
        plugins.configurationChanged()
    }

    /// Store reservation of a plugin edit cancelled while its VM had not confirmed the stop.
    private var pluginPermitAfterStop: OperationPermit?

    func ownsPluginStopPermit(_ permit: OperationPermit) -> Bool {
        switch permit.kind {
        case .configurePlugin: return pluginEdit?.permit == permit
        case .exportBackup: return operation == permit
        default: return false
        }
    }

    /// Permit whose owner finished (or failed) while VZ had not confirmed the stop. Outside quit it
    /// stays reserved until teardown proves the VM stopped, so no other writer can take the account.
    private var releaseAfterStop: OperationPermit?
    /// Set by a forced stop of a live VM outside quit; cleared by teardown.
    private var permitReleaseAwaitsStop = false

    func finishOperation(_ permit: OperationPermit) {
        guard operation == permit else { return }
        operationCancel = nil
        if !admissionClosed, stopWedged || vmState == .stopping || permitReleaseAwaitsStop {
            releaseAfterStop = permit
            return
        }
        releaseAfterStop = nil
        store.release(permit)
        operation = nil
        plugins.permissionChanged()
        desktopApps.permissionChanged()
        desktopApps.operationFinished()
    }

    func requireStopped(_ permit: OperationPermit) throws {
        guard !stopWedged, operation == permit, vm == nil, vmState == .stopped,
              !MediaOccupancy.shared.occupies(paths.accountDir(id)) else {
            throw RuntimeError("环境尚未停止，磁盘未更改")
        }
    }

    /// Holds the account from the stop request through the caller's final start callback or error.
    /// A callback cancelled by app quit or force-stop fires `onFailure(CancellationError())` once
    /// so async callers awaiting this operation never leak a continuation.
    @discardableResult
    func runStoppedOperation(_ kind: OperationKind, requestStop: ((@escaping () -> Void) -> Void)? = nil,
                             onFailure: @escaping (Error) -> Void,
                             perform: @escaping (OperationPermit) throws -> Void) -> Bool {
        guard let permit = beginOperation(kind) else { return false }
        var settled = false
        registerOperationCancel { [weak self] in
            guard !settled else { return }
            settled = true
            self?.finishOperation(permit)
            onFailure(CancellationError())
        }
        let stopped = { [weak self] in
            guard let self, !settled else { return }
            guard self.operation == permit else {
                settled = true
                onFailure(CancellationError())
                return
            }
            settled = true
            self.registerOperationCancel(nil)
            do {
                try self.requireStopped(permit)
                if kind == .restart { self.finishOperation(permit) }
                try perform(permit)
            } catch {
                self.finishOperation(permit)
                onFailure(error)
            }
        }
        if let requestStop { requestStop(stopped) }
        else { stop(owner: permit, completion: stopped) }
        return true
    }

    var lifecycleRefusal: String? { lifecycleRefusal(for: nil) }

    private func lifecycleRefusal(for owner: OperationPermit?) -> String? {
        if admissionClosed { return "cchouse 正在退出" }
        if stopWedged || MediaOccupancy.shared.occupies(paths.accountDir(id)) { return "环境未能停止，请重启 cchouse" }
        if upgradeTask != nil, owner != operation { return operationStatus }
        switch store.state(of: id, owner: owner) {
        case .absent: return "环境不存在"
        case .idle: return owner == nil ? nil : "环境操作已取消"
        case .operating(let permit):
            return owner == permit || (owner == nil && pluginEdit?.permit == permit) ? nil : permit.kind.status
        case .recovering: return "正在恢复环境"
        case .blocked(.bind): return "网络绑定尚未恢复，请重启 cchouse"
        case .blocked(.reset): return "正在恢复环境，请重启 cchouse"
        case .blocked: return "环境有未完成的操作，暂不可用"
        }
    }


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

    /// Whether a VZ callback is about the live VM (not an earlier instance this runtime already replaced).
    private func isCurrent(_ machine: ObjectIdentifier) -> Bool {
        vm.map(ObjectIdentifier.init) == machine
    }

    /// Releases VM, gateway (after the VM — it owns the guest fd) and Xray.
    func teardown(error: String?) {
        plugins.proxy.closeAll()
        plugins.disconnected()
        desktopApps.endVM()
        desktopMaintenance = false
        onExternalSessionsRevoked?()
        shareFence.stopped()
        lastShareMountError = nil
        lastGuestdBootID = nil
        lastSyncedGuestTimeZone = nil
        geoSyncGeneration &+= 1
        pingEpoch = UUID()
        cancelWakeClockSync()
        let stoppedVM = readyVM
        readyVM = nil
        healthTimer?.invalidate(); healthTimer = nil
        statusTimer?.invalidate(); statusTimer = nil
        guest.close()
        terminal.close()
        netGate.close()
        cancelAllProbes()
        bindingRetry = nil
        vm = nil
        waitingForStartToStop = false
        hardStopInFlight = false
        hardStopRetryScheduled = false
        hardStopDeadline = nil
        stopWedged = false
        #if DEBUG
        stopTargetForTesting = nil
        #endif
        pluginShareRoot = nil
        pluginStoreUnavailable = false
        folderPins = [:]
        mountedShares = nil
        unconfirmedBirths.removeAll()
        applyIMEState(.inactive)
        vmView?.setGuestMachine(nil)
        let gw = gateway, x = xray
        gateway = nil
        upstream = nil
        if gw != nil { hasNetworkActivity = true }
        if x.isRunning { hasNetworkActivity = true }
        gatewayQueue.async { gw?.stop() }
        netQueue.async { x.stop() }
        vmState = .stopped
        bootedMode = nil
        bootedResources = nil
        activeBootNetworkOverride = nil
        transferShare = nil
        netConnected = false
        clearNetworkDegraded()
        reconnecting = false
        liveProbe = nil
        clearRecheck()
        pendingHostPath = nil
        hostOutageReason = nil
        gatewayFlushFailed = false
        arming.reset()
        cancelReconnectStability()
        bootText = nil
        guiReady = false
        guestStartup = .waiting
        guestBuild = nil
        // Per-boot network decisions never carry over: a new boot reconnects and re-checks the exit IP.
        holdForUser = false
        acceptIPChange = false
        if let error { lastError = error }
        if let stoppedVM {
            flushStartWaiters(for: stoppedVM, error.map { .failure(RuntimeError($0)) } ?? .failure(RuntimeError("已关机")))
        }
        // VZ confirmed the stop (or quit already revoked writes): hand back a permit held for it.
        permitReleaseAwaitsStop = false
        if let held = releaseAfterStop { finishOperation(held) }
        releaseAfterStop = nil
        if let held = pluginPermitAfterStop {
            pluginPermitAfterStop = nil
            store.release(held)
            plugins.configurationChanged()
        }
        // A confirmed stop releases its disk claim; a quit teardown of an unstopped VM keeps it.
        MediaOccupancy.shared.refresh()
        // Last: a waiter may start the next VM (restart).
        let stopped = stopWaiters
        stopWaiters.removeAll()
        stopped.forEach { $0() }
    }

    /// Sets the guest clock to the host's (after guestd connects and after the Mac wakes: a VM that
    /// slept with it keeps the old time, breaking TLS / OAuth). Older guestd ignores the op.
    func syncGuestClock() {
        guard vmState == .running || vmState == .starting else { return }
        guest.send(.syncTime(unixSecs: Int(Date().timeIntervalSince1970)))
    }

    private func cancelWakeClockSync() {
        wakeClockSyncID = nil
        wakeClockSyncTask?.cancel()
        wakeClockSyncTask = nil
    }

    private var resolvedWakeClockSyncDelays: [Duration] {
        #if DEBUG
        if let override = wakeClockSyncDelaysForTesting { return override }
        #endif
        return Self.defaultWakeClockSyncDelays
    }

    private func performGuestClockSyncAttempt() async -> Bool {
        #if DEBUG
        if let override = guestClockSyncAttemptForTesting {
            return await override()
        }
        #endif
        do {
            _ = try await guest.sendAsync(.syncTime(unixSecs: Int(Date().timeIntervalSince1970)), timeout: 3)
            return true
        } catch {
            return false
        }
    }

    /// Retries `sync_time` on a short bounded schedule (0 s / 1 s / 3 s) after Mac sleep/wake until
    /// guestd confirms or the VM stops/restarts, avoiding stale guest clocks breaking TLS / OAuth.
    func syncGuestClockWithRetry() {
        cancelWakeClockSync()
        guard vmState == .running || vmState == .starting else { return }
        let targetVM = readyVM
        let delays = resolvedWakeClockSyncDelays
        let wakeID = UUID()
        wakeClockSyncID = wakeID
        wakeClockSyncTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.wakeClockSyncID == wakeID {
                    self.wakeClockSyncID = nil
                    self.wakeClockSyncTask = nil
                }
            }
            for delay in delays {
                if delay > .zero {
                    do { try await ContinuousClock().sleep(for: delay) } catch { return }
                }
                guard !Task.isCancelled,
                      self.wakeClockSyncID == wakeID,
                      self.vmState == .running || self.vmState == .starting,
                      self.readyVM == targetVM else { return }
                if await self.performGuestClockSyncAttempt() { return }
            }
        }
    }

    /// Mac sleep/wake recovery: retries guest clock sync until confirmed (fixed-node network
    /// gating and exit-IP verification are handled by `HostNetworkWatcher.hostWillSleep`/`hostDidWake`).
    func handleHostWake() {
        guard vmState == .running || vmState == .starting else { return }
        syncGuestClockWithRetry()
    }

    // MARK: display scale (1x / 2x)

    /// Backing scale of the screen showing this account (1 or 2); follows the window between screens.
    private(set) var displayScale = DisplayMetrics.scale(of: NSScreen.main)

    /// Window moved to another screen / the screen's scale changed (GuestDisplayView).
    func screenChanged(_ screen: NSScreen?) {
        let s = DisplayMetrics.scale(of: screen)
        guard s != displayScale else { return }
        displayScale = s
        sendDisplayScale()
    }

    private func sendDisplayScale() {
        guard guest.isConnected else { return }
        guest.send(.displayScale(displayScale))
    }

    // MARK: color scheme (#288)

    /// The App's effective appearance, mirrored into the guest's GTK theme and Chromium.
    private(set) var colorScheme = GuestColorScheme.light

    /// AppModel forwards every change of `NSApp.effectiveAppearance` (system switch or 偏好设置「外观」).
    func setColorScheme(_ scheme: GuestColorScheme) {
        guard scheme != colorScheme else { return }
        colorScheme = scheme
        sendColorScheme()
    }

    /// Best effort: an older guestd answers `ok: false` for the unknown op, which changes nothing here.
    private func sendColorScheme() {
        guard guest.isConnected else { return }
        guest.send(.colorScheme(colorScheme))
    }

    // MARK: timezone sync (#453)

    /// Effective network mode for timezone policy: any fixed-node account (configured or booted)
    /// must never fall back to or observe the macOS host timezone.
    private var geoTimeZoneMode: NetworkMode {
        (config.network == .fixedNode || bootedMode == .fixedNode) ? .fixedNode : (bootedMode ?? config.network)
    }

    /// Resolves the IANA timezone for this guest while enforcing the anti-host-leak invariant.
    func resolvedGuestTimeZone() -> String {
        GeoTimeZone.resolve(
            mode: geoTimeZoneMode,
            liveProbeTimezone: liveProbe?.timezone,
            persistedProbeTimezone: config.lastProbe?.timezone,
            hostTimezone: self.hostTimeZoneIdentifier()
        )
    }

    /// Best effort: an older guestd answers `ok: false` for the unknown op, which changes nothing here.
    /// `lastSyncedGuestTimeZone` is recorded only after guestd confirms `ok: true` for the current
    /// request generation. In `fixed_node` mode, a guest rejection of a non-`Etc/UTC` timezone
    /// immediately falls back to `Etc/UTC` so a prior host timezone can never linger on the guest.
    func syncGuestGeo(force: Bool = false) {
        guard vmState == .running || vmState == .starting, guest.isConnected else { return }
        let timezone = resolvedGuestTimeZone()
        if !force, lastSyncedGuestTimeZone == timezone { return }
        if force { lastSyncedGuestTimeZone = nil }
        geoSyncGeneration &+= 1
        let generation = geoSyncGeneration
        sendGuestGeo(timezone,
                     generation: generation,
                     allowFallback: geoTimeZoneMode == .fixedNode && timezone != GeoTimeZone.fallback)
    }

    private func sendGuestGeo(_ timezone: String, generation: UInt64, allowFallback: Bool) {
        guest.send(.syncGeo(timezone: timezone)) { [weak self] result in
            guard let self, self.geoSyncGeneration == generation,
                  self.vmState == .running || self.vmState == .starting,
                  self.guest.isConnected else { return }
            switch result {
            case .success:
                self.lastSyncedGuestTimeZone = timezone
            case .failure(let error):
                if allowFallback,
                   self.geoTimeZoneMode == .fixedNode,
                   timezone != GeoTimeZone.fallback,
                   !(error is CancellationError) {
                    self.sendGuestGeo(GeoTimeZone.fallback, generation: generation, allowFallback: false)
                }
            }
        }
    }

    /// Forwarded by AppModel on `NSSystemTimeZoneDidChange`.
    /// Only `host_direct` and `offline` VMs follow the host timezone; `fixed_node` is strictly ignored.
    func handleHostTimeZoneChanged() {
        guard geoTimeZoneMode != .fixedNode else { return }
        syncGuestGeo()
    }

    // MARK: host network changes

    var hasLiveFixedNetwork: Bool {
        (vmState == .starting || vmState == .running) && mode == .fixedNode && bootedMode == .fixedNode
    }

    #if DEBUG
    /// Tests drive the network entries against a real gateway without booting a VM.
    func attachGatewayForTesting(_ gateway: Gateway) { self.gateway = gateway }
    #endif

    private func publishHostRevocation() {
        hostRevocation.publish(armed: hasLiveFixedNetwork && !admissionClosed, gateway: gateway)
    }

    /// Revoke the old authorization before waiting for the gateway to discard its flows. The watcher
    /// queue normally revoked through `hostRevocation` already; then only the account state is settled.
    func hostNetworkInvalidated(_ signature: NetworkChangeFilter.Signature,
                                reason: HostOutageReason = .network) {
        guard hasLiveFixedNetwork else { return }
        let alreadyRevoked = pendingHostPath != nil
        pendingHostPath = signature
        if alreadyRevoked {
            if reason == .network, hostOutageReason != .network {
                hostOutageReason = .network
                networkLog.record(.hostNetworkInvalidated)
            }
            return
        }
        let revokedOffMain = hostRevocation.claimForMainActor()
        guard revokedOffMain || netGate.acceptsTraffic else { return }
        if !revokedOffMain { _ = netGate.advance() }
        hostOutageReason = reason
        if reason == .sleep && !holdForUser && !gatewayFlushFailed {
            lastError = nil
        }
        networkLog.record(reason == .sleep ? .hostSleepGated : .hostNetworkInvalidated)
        acceptIPChange = false
        upstream = nil
        pauseNetwork(revokeGate: false, pauseGateway: !revokedOffMain)
        reconnecting = false
    }

    /// Manual retry can use the restored path immediately. Automatic recovery stays debounced.
    func hostNetworkRestored(_ signature: NetworkChangeFilter.Signature) {
        guard pendingHostPath?.satisfied == false else { return }
        pendingHostPath = signature
    }

    /// The watcher has seen a usable path through the debounce interval. `hostEpoch` is the epoch of
    /// that path: a switch or loss classified since makes this recovery stale, and it changes nothing.
    func hostNetworkRecovered(hostEpoch: UInt64? = nil) {
        guard pendingHostPath != nil, hostRevocation.endOutage(expectedHostEpoch: hostEpoch) else { return }
        pendingHostPath = nil
        networkLog.record(.hostNetworkRecovered)
        guard hasLiveFixedNetwork, netGate.acceptsTraffic,
              let secret = networkRetrySecret(userInitiated: false) else {
            if hostOutageReason == .sleep { hostOutageReason = nil }
            return
        }
        connectNetwork(secret: secret, userInitiated: false, hostEpoch: hostEpoch)
    }

    private func flushStartWaiters(for instance: UUID, _ r: Result<Void, Error>) {
        let w = startWaiters.removeValue(forKey: instance) ?? []
        w.forEach { $0(r) }
    }

    // MARK: network (zero direct)

    func makeGateway(for instance: UUID) throws -> Gateway {
        let revocation = hostRevocation
        return try Gateway(callbackQueue: gatewayQueue, onFlushFailure: { [weak self] in
            revocation.gatewayPaused(vm: instance)
            revocation.markFlushFailed(vm: instance)
            DispatchQueue.main.async { [weak self] in self?.recordGatewayFlushFailure(for: instance) }
        }) { [weak self] state, epoch in
            if state == .pausedDisconnected { revocation.gatewayPaused(vm: instance, epoch: epoch) }
            DispatchQueue.main.async { [weak self] in self?.gatewayStateChanged(state, epoch: epoch, instance: instance) }
        }
    }

    func recordGatewayFlushFailure(for instance: UUID?) {
        // This failure belongs to the VM's sole NIC, even if its arming or host path changed.
        guard let instance, instance == readyVM, vmState == .starting || vmState == .running,
              !gatewayFlushFailed else { return }
        gatewayFlushFailed = true
        hostOutageReason = .network
        netGate.close()
        bindingRetry = nil
        upstream = nil
        pauseNetwork(pauseGateway: false)
        reconnecting = false
        networkLog.record(.gatewayPaused)
        lastError = Self.gatewayFlushFailure
    }

    func gatewayStateChanged(_ state: Gateway.State, epoch: UInt64, instance: UUID) {
        guard instance == readyVM, netGate.acceptsTraffic, pendingHostPath == nil else { return }
        handle(arming.callback(state, epoch: epoch))
    }

    func gatewayDidArm(_ epoch: UInt64, generation: Int) {
        guard netGeneration == generation, netGate.acceptsTraffic, pendingHostPath == nil else { return }
        if arming.armedEpoch != epoch { cancelReconnectStability() }
        armedGeneration = generation
        handle(self.arming.armed(epoch))
    }

    /// Acts on what the gateway said about the *current* upstream. A failure is reported whether it is
    /// the first probe after arming or a later loss, so the retry loop can never wait on a callback
    /// that already came and went.
    private func handle(_ verdict: GatewayArming.Verdict) {
        switch verdict {
        case .ignore: return
        case .connected:
            if !netConnected {
                netConnected = true
                networkLog.record(.connected)
            }
            plugins.networkChanged(generation: armedGeneration)
            reconnecting = false
            hostOutageReason = nil
            lastError = nil
            startReconnectStabilityCheck()
        case .failed:
            guard vmState == .running || vmState == .starting else { return }
            if hostOutageReason == .sleep { hostOutageReason = .network }
            networkLog.record(.gatewayPaused)
            plugins.networkChanged(generation: nil)
            netConnected = false
            lastError = Self.gatewayProbeFailure
            scheduleReconnect(reason: Self.gatewayProbeFailure)
        }
    }

    static let gatewayProbeFailure = "经代理的连接检查未通过（超时或无响应，可能是代理延迟过高或已断开），已暂停联网并自动重试。"
    static let gatewayFlushFailure = "网络连接未能及时重置，已暂停联网。请关机后重新启动环境。"

    private func startReconnectStabilityCheck() {
        guard stabilityCheck == nil, reconnectBackoff.attempts > 0, let epoch = arming.armedEpoch else { return }
        let generation = netGeneration
        let deadline = reconnectBackoff.connected(epoch: epoch, now: .now)
        stabilityCheck = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard !Task.isCancelled else { return }
            self?.finishReconnectStabilityCheck(epoch: epoch, generation: generation)
        }
    }

    func finishReconnectStabilityCheck(epoch: UInt64, generation: Int, now: ContinuousClock.Instant = .now) {
        let wasReady = desktopNetworkReady
        guard generation == netGeneration, arming.armedEpoch == epoch, netConnected,
              reconnectBackoff.clearIfStable(epoch: epoch, now: now) else { return }
        cancelReconnectStability()
        retryCount = reconnectBackoff.attempts
        if wasReady != desktopNetworkReady { desktopApps.permissionChanged() }
    }

    private func cancelReconnectStability() {
        stabilityCheck?.cancel()
        stabilityCheck = nil
        reconnectBackoff.cancelStability()
    }

    private func resetReconnectBackoff() {
        cancelReconnectStability()
        reconnectBackoff = ReconnectBackoff()
        retryCount = 0
    }

    func requireExitConfirmation(expected: String, observed: String) {
        networkLog.record(.exitIPChanged)
        hostOutageReason = nil
        lastError = "出口 IP 已变化（\(expected) → \(observed)），\(AccountPhase.pausedDisconnected.label)。确认无误后点「重试」。"
        holdForUser = true
        pauseNetwork()
        reconnecting = false
    }

    /// User-confirmed pause when the exit IP is flagged as risky (KYC / banned).
    /// Immediately revokes gateway traffic and holds reconnection until the user replaces the network or explicitly retries.
    @discardableResult
    func pauseNetworkForFlaggedExit(ip: String, reason: FlaggedExitReason) -> Bool {
        guard vmState == .running, mode == .fixedNode, bootedMode == .fixedNode, netConnected else {
            return false
        }
        hostOutageReason = nil
        holdForUser = true
        lastError = "出口 IP（\(ip)）已标记为「\(reason.shortLabel)」，\(AccountPhase.pausedDisconnected.label)。请更换网络，或确认风险后点「重试」。"
        pauseNetwork()
        reconnecting = false
        return true
    }

    func cancelAllProbes() {
        recheckProbeID = nil
        probeTracker.cancelAll()
    }

    /// Enqueues Xray / gateway teardown barriers into a shared `DispatchGroup` during App quit.
    /// Returns `false` synchronously when no network work was queued for this runtime.
    @discardableResult
    func enqueueNetworkDrainForQuit(into group: DispatchGroup) -> Bool {
        cancelAllProbes()
        guard hasNetworkActivity || xray.isRunning else { return false }
        let x = xray
        group.enter()
        netQueue.async {
            x.stop()
            group.leave()
        }
        group.enter()
        gatewayQueue.async {
            group.leave()
        }
        return true
    }

    private var resolvedProbeHelper: URL? {
        #if DEBUG
        if let override = probeHelperOverrideForTesting { return override }
        #endif
        return Helpers.nethelper
    }

    private var resolvedProbeSigkillGrace: TimeInterval {
        #if DEBUG
        if let override = probeSigkillGraceForTesting { return override }
        #endif
        return 1.0
    }

    /// Immediately revokes all guest flows without blocking the main actor on gateway FFI.
    /// Never routes elsewhere.
    private func pauseNetwork(revokeGate: Bool = true, pauseGateway: Bool = true) {
        if revokeGate && netGate.acceptsTraffic { _ = netGate.advance() }
        plugins.networkChanged(generation: nil)
        armedGeneration = nil
        arming.reset()
        cancelReconnectStability()
        netConnected = false
        clearNetworkDegraded()
        cancelAllProbes()
        clearRecheck()
        guard pauseGateway, !gatewayFlushFailed, let gateway else { return }
        if gateway.hasFlushFailed {
            hostRevocation.markFlushFailed(vm: readyVM)
            recordGatewayFlushFailure(for: readyVM)
            return
        }
        hasNetworkActivity = true
        let revocation = hostRevocation
        let vmID = readyVM
        gatewayQueue.async { [weak self] in
            if gateway.pause() == .flushFailed {
                revocation.markFlushFailed(vm: vmID)
                DispatchQueue.main.async { [weak self] in
                    self?.recordGatewayFlushFailure(for: vmID)
                }
            }
        }
    }

    /// `hostEpoch` binds the attempt to the host path it was decided on (nil: the current one).
    private func connectNetwork(secret: ProxySecret, userInitiated: Bool, hostEpoch: UInt64? = nil) {
        guard netGate.acceptsTraffic, hasLiveFixedNetwork, pendingHostPath == nil, let gw = gateway else {
            if hostOutageReason == .sleep && pendingHostPath == nil { hostOutageReason = nil }
            return
        }
        let authorization = hostRevocation.beginConnect(expectedHostEpoch: hostEpoch)
        guard case .granted(let gen, let admittedEpoch) = authorization else {
            if case .hostPathUnusable = authorization {
                // E.g. a boot while the Mac is offline: the watcher's restoration and recovery resume it.
                pendingHostPath = NetworkChangeFilter.Signature(satisfied: false, interfaces: [])
                if hostOutageReason == .sleep { hostOutageReason = .network }
            }
            return
        }
        hasNetworkActivity = true
        cancelAllProbes()
        let gate = netGate
        let revocation = hostRevocation
        let commands = gatewayQueue
        let probes = probeQueue
        let tracker = probeTracker
        let x = xray
        let vmID = readyVM
        let helper = resolvedProbeHelper
        let sigkillGrace = resolvedProbeSigkillGrace
        #if DEBUG
        let startUpstream = startUpstreamForTesting
        let onSetProxy = onGatewaySetProxyForTesting
        #endif
        reconnecting = true
        if userInitiated { acceptIPChange = true; holdForUser = false }
        let expectedIP = config.lastProbe?.ip
        let onUnexpectedExit: @Sendable (Int32) -> Void = { [weak self] code in
            guard let revoked = gate.advance(ifCurrent: gen) else { return }
            commands.async { [weak self] in
                do { try gate.admit(revoked) } catch { return }
                let failure = gw.pause()
                if failure == .flushFailed { revocation.markFlushFailed(vm: vmID) }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if failure == .flushFailed {
                        self.recordGatewayFlushFailure(for: vmID)
                        return
                    }
                    guard self.netGeneration == revoked else { return }
                    if self.hostOutageReason == .sleep { self.hostOutageReason = .network }
                    self.networkLog.record(.xrayExited)
                    self.netConnected = false
                    self.scheduleReconnect(reason: "xray 退出（\(code)）")
                }
            }
        }
        let finishConnect: @Sendable (Result<(UpstreamEndpoint, ProxyProbe.Result), Error>) -> Void = { [weak self] outcome in
            DispatchQueue.main.async {
                guard let self, self.netGeneration == gen else { return }
                switch outcome {
                case .failure(is CancellationError):
                    return
                case .failure(let e):
                    if self.hostOutageReason == .sleep { self.hostOutageReason = .network }
                    self.networkLog.record(.connectProbeFailed)
                    self.lastError = "\(e)"
                    if let pe = e as? ProxyProbe.ProbeError, pe.needsUserAction {
                        // Retrying the same node cannot fix this (e.g. fake-ip DNS); wait for the user.
                        self.holdForUser = true
                        self.reconnecting = false
                        self.pauseNetwork()
                        return
                    }
                    self.scheduleReconnect(reason: "\(e)")
                case .success(let (ep, probe)):
                    if let expectedIP, expectedIP != probe.ip, !self.acceptIPChange {
                        self.requireExitConfirmation(expected: expectedIP, observed: probe.ip)
                        return
                    }
                    self.acceptIPChange = false
                    self.recordProbe(probe)
                    self.upstream = ep
                    guard self.hasLiveFixedNetwork else { self.pauseNetwork(); return }
                    commands.async {
                        do {
                            // Validation is ordered with pause/stop. A command already admitted here
                            // finishes before the corresponding pause. The gate lock never spans FFI.
                            try revocation.admit(gen, hostEpoch: admittedEpoch)
                            guard !gw.hasFlushFailed else { throw HostRevocationHandle.FlushFailed() }
                            #if DEBUG
                            onSetProxy?(ep)
                            #endif
                            let epoch = try gw.setProxy(ipv4: ep.ipv4, port: ep.port, user: ep.user, pass: ep.pass)
                            if let vmID { revocation.recordGatewayArming(vm: vmID, epoch: epoch, generation: gen) }
                            DispatchQueue.main.async {
                                // Waits for the gateway's first probe: `.connected` clears the error, a
                                // PAUSED for this epoch (even one that already arrived) schedules the retry.
                                self.gatewayDidArm(epoch, generation: gen)
                            }
                        } catch is NetGate.Revoked, is HostRevocationHandle.HostPathSuperseded, is HostRevocationHandle.FlushFailed {
                            // The superseding attempt or terminal flush failure owns the pause; this arm never entered setProxy.
                            return
                        } catch {
                            let flushFailed = (error as? Gateway.Failure) == .flushFailed || gw.pause() == .flushFailed
                            if flushFailed { revocation.markFlushFailed(vm: vmID) }
                            DispatchQueue.main.async {
                                if flushFailed {
                                    self.recordGatewayFlushFailure(for: vmID)
                                    return
                                }
                                guard self.netGeneration == gen else { return }
                                if self.hostOutageReason == .sleep { self.hostOutageReason = .network }
                                self.networkLog.record(.connectSetProxyFailed)
                                let formatted = UserErrorFormatter.message(error)
                                self.lastError = formatted
                                self.scheduleReconnect(reason: formatted)
                            }
                        }
                    }
                }
            }
        }
        netQueue.async {
            guard gate.current == gen else { return }
            let ep: UpstreamEndpoint
            do {
                #if DEBUG
                if let startUpstream {
                    ep = try startUpstream(secret, onUnexpectedExit)
                } else {
                    ep = try x.start(secret: secret, onUnexpectedExit: onUnexpectedExit)
                }
                #else
                ep = try x.start(secret: secret, onUnexpectedExit: onUnexpectedExit)
                #endif
            } catch {
                finishConnect(.failure(error))
                return
            }
            guard gate.current == gen else {
                if !gate.acceptsTraffic { x.stop() }
                return
            }
            // Decouple blocking ProxyProbe from serial `netQueue` so retry / switch / stop never stall behind a 25 s probe.
            let token = ProxyProbe.Cancellation(sigkillGrace: sigkillGrace)
            let probeID = tracker.register(token)
            guard gate.current == gen else {
                tracker.cancel(probeID)
                if !gate.acceptsTraffic { x.stop() }
                return
            }
            probes.async {
                defer { tracker.unregister(probeID) }
                let outcome = Result { () throws -> (UpstreamEndpoint, ProxyProbe.Result) in
                    // Probe the exit (HTTPS via nethelper) and the gateway's DNS path through the same
                    // upstream before any guest traffic flows.
                    return (ep, try ProxyProbe(proxy: ep.probeEndpoint).run(helper: helper, cancellation: token))
                }
                if token.isCancelled || gate.current != gen { return }
                finishConnect(outcome)
            }
        }
    }

    private func scheduleReconnect(reason: String) {
        guard netGate.acceptsTraffic, hasLiveFixedNetwork, pendingHostPath == nil, !holdForUser else { return }
        pauseNetwork()
        guard !gatewayFlushFailed, !hostRevocation.isFlushFailed(for: readyVM), gateway?.hasFlushFailed != true else { return }
        reconnecting = true
        let delay = reconnectBackoff.failed()
        retryCount = reconnectBackoff.attempts
        let gen = netGeneration
        let waitInterval: DispatchTimeInterval
        #if DEBUG
        if let override = reconnectBackoffDelayForTesting {
            waitInterval = .milliseconds(max(1, Int(override * 1000)))
        } else {
            waitInterval = .seconds(Int(delay.components.seconds))
        }
        #else
        waitInterval = .seconds(Int(delay.components.seconds))
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + waitInterval) { [weak self] in
            guard let self, self.netGeneration == gen, !self.netConnected else { return }
            self.reconnectNow(userInitiated: false)
        }
    }

    /// 重试 button / retry loop: same node, fresh Xray, fresh credentials.
    func reconnectNow(userInitiated: Bool = true) {
        guard hasLiveFixedNetwork else { return }
        let hostEpoch = hostRevocation.currentHostEpoch
        guard let secret = networkRetrySecret(userInitiated: userInitiated) else { return }
        if userInitiated {
            networkLog.record(.manualRetry)
            pendingHostPath = nil
            hostOutageReason = nil
            hostRevocation.endOutage(expectedHostEpoch: hostEpoch)
        }
        pauseNetwork(revokeGate: false)
        connectNetwork(secret: secret, userInitiated: userInitiated, hostEpoch: hostEpoch)
    }

    func networkRetrySecret(userInitiated: Bool) -> ProxySecret? {
        guard !gatewayFlushFailed, !hostRevocation.isFlushFailed(for: readyVM), gateway?.hasFlushFailed != true else { return nil }
        if let pendingHostPath {
            guard userInitiated else { return nil }
            guard pendingHostPath.satisfied else {
                let message = "这台 Mac 尚未联网，请稍后重试。"
                if holdForUser, let lastError {
                    if !lastError.hasSuffix(message) { self.lastError = "\(lastError) \(message)" }
                } else {
                    lastError = message
                }
                return nil
            }
        }
        guard userInitiated || !holdForUser else { return nil }
        guard !store.bindingPending(id) else { pauseNetwork(); return nil }
        let secret: ProxySecret
        if netGate.acceptsTraffic {
            guard let active = try? store.secrets.load(id) else {
                lastError = "没有找到该环境的代理信息（\(store.secrets.kind.label)）"
                return nil
            }
            secret = active
        } else {
            guard userInitiated, let proof = bindingRetry, proof.generation == netGeneration,
                  Self.canResumeBindingVM(expected: proof.vm, current: readyVM, running: vmState == .running,
                                          fixedNodeLocked: store.isFixedNodeLocked(id)),
                  lifecycleRefusal == nil else { return nil }
            guard config == proof.config else {
                onBindingRetryConfigChanged?()
                return nil
            }
            guard (try? store.ensureLayout()) != nil, let persisted = try? store.load(id) else { return nil }
            guard persisted == proof.config else {
                onBindingRetryConfigChanged?()
                return nil
            }
            guard (try? store.secrets.load(id)) == proof.secret else { return nil }
            secret = proof.secret
            bindingRetry = nil
            netGate.open()
        }
        if userInitiated {
            _ = reconnectBackoff.failed()
            retryCount = reconnectBackoff.attempts
            holdForUser = false
        }
        return secret
    }

    /// One-shot waiters for the guest's next `clipboard_changed` (control `guest_clipboard_wait`).
    private var clipboardWaiters: [UUID: (String?) -> Void] = [:]

    func nextGuestClipboard(timeout: TimeInterval, completion: @escaping (String?) -> Void) {
        let key = UUID()
        clipboardWaiters[key] = completion
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.clipboardWaiters.removeValue(forKey: key)?(nil)
        }
    }

    private func flushClipboardWaiters(_ text: String) {
        let waiters = clipboardWaiters.values
        clipboardWaiters.removeAll()
        waiters.forEach { $0(text) }
    }

    static let fixedNodeBindingStatus = "正在切换网络…"

    nonisolated static func canResumeBindingVM(expected: UUID, current: UUID?, running: Bool, fixedNodeLocked: Bool) -> Bool {
        expected == current && running && fixedNodeLocked
    }

    var willRestartWhenApplyingNode: Bool { vmState == .running && bootedMode == .hostDirect }

    var canApplyNodeBinding: Bool {
        activeBootNetworkOverride == nil && (vmState == .stopped || vmState == .running)
    }

    /// The fixed-node commit only runs from the stop acknowledgement. A failed detach still requests
    /// an immediate hard stop and deliberately discards the commit.
    static func stopForFixedNodeBinding(detach: () -> Bool, hardStop: (@escaping () -> Void) -> Void,
                                        afterStop: @escaping () -> Void) throws {
        guard detach() else {
            hardStop({})
            throw RuntimeError("未能断开本机网络，已请求关机。请关机后重试绑定")
        }
        hardStop(afterStop)
    }

    /// Running NAT guests must disconnect and stop before the new mode can become visible or durable.
    /// Offline and fixed-node guests already use the only allowed gateway NIC.
    func applyNewNode(secret: ProxySecret, node: NodeSpec, probe: ProxyProbe.Result?,
                      restarted: ((Result<Void, Error>) -> Void)? = nil) throws {
        if let refusal = lifecycleRefusal { throw RuntimeError(refusal) }
        guard activeBootNetworkOverride == nil else {
            throw RuntimeError("当前处于临时离线维护状态，请等待完成后再绑定网络")
        }
        guard canApplyNodeBinding else { throw RuntimeError("请等环境启动或关机后再绑定网络") }
        guard NetworkMode.canTransition(from: mode, to: .fixedNode) else {
            throw AccountStore.StoreError.illegalTransition(from: mode, to: .fixedNode)
        }
        guard let permit = beginOperation(.bind) else { throw RuntimeError("环境正在执行其他操作") }
        var waitsForNewVM = false
        defer { if !waitsForNewVM { finishOperation(permit) } }
        if willRestartWhenApplyingNode {
            guard let machine = vm else { throw RuntimeError("未找到正在运行的环境") }
            waitsForNewVM = true
            isBindingFixedNode = true
            bootText = Self.fixedNodeBindingStatus
            do {
                try Self.stopForFixedNodeBinding(detach: {
                    let devices = machine.networkDevices
                    for device in devices { device.attachment = nil }
                    return !devices.isEmpty && devices.allSatisfy { $0.attachment == nil }
                }, hardStop: { finished in
                    stop(immediate: true, owner: permit, completion: finished)
                }, afterStop: { [weak self] in
                    guard let self else { return }
                    self.finishFixedNodeBinding(secret: secret, node: node, probe: probe, permit: permit,
                                                restarted: restarted) { completion in
                        self.start(bootText: Self.fixedNodeBindingStatus, owner: permit, completion: completion)
                    }
                })
            } catch {
                waitsForNewVM = false
                isBindingFixedNode = false
                bootText = nil
                throw error
            }
            return
        }

        // Revoke authorization and queue the ordered gateway pause before the first transaction write.
        // On error the old generation stays revoked even if a probe that was already queued returns.
        let priorGeneration = netGeneration
        let captureOriginal = mode == .fixedNode && netGate.acceptsTraffic
        // The new binding connects only if the host path is still the one it was confirmed on.
        let hostEpoch = hostRevocation.currentHostEpoch
        netGate.close()
        cancelAllProbes()
        pauseNetwork()
        upstream = nil
        reconnecting = false
        if !gatewayFlushFailed, captureOriginal, let vmID = readyVM, vmState == .running, store.isFixedNodeLocked(id) {
            bindingRetry = (try? store.secrets.load(id)).map { (netGeneration, vmID, config, $0) }
        } else if bindingRetry?.generation == priorGeneration {
            bindingRetry?.generation = netGeneration
        } else {
            bindingRetry = nil
        }
        try persistNodeBinding(secret: secret, node: node, probe: probe, owner: permit)
        guard vmState == .running || vmState == .starting else { return }
        if bootedMode == .offline { bootedMode = .fixedNode }
        syncGuestGeo()
        guard !gatewayFlushFailed, !hostRevocation.isFlushFailed(for: readyVM), gateway?.hasFlushFailed != true else { return }
        netGate.open()
        resetReconnectBackoff()
        holdForUser = false
        if pendingHostPath?.satisfied == false {
            acceptIPChange = true  // This binding was confirmed by the user. Apply it when the path returns.
            lastError = "网络设置已保存，等待这台 Mac 重新联网。"
            return
        }
        pendingHostPath = nil
        hostOutageReason = nil
        hostRevocation.endOutage(expectedHostEpoch: hostEpoch)
        connectNetwork(secret: secret, userInitiated: true, hostEpoch: hostEpoch)
    }

    /// Commits the binding after the old VM's stop acknowledgement, then starts the new VM.
    func finishFixedNodeBinding(secret: ProxySecret, node: NodeSpec, probe: ProxyProbe.Result?,
                                permit: OperationPermit, restarted: ((Result<Void, Error>) -> Void)?,
                                startBoundVM: (@escaping (Result<Void, Error>) -> Void) -> Void) {
        guard operation == permit else { return }
        isBindingFixedNode = false
        do {
            try requireStopped(permit)
            try persistNodeBinding(secret: secret, node: node, probe: probe, owner: permit)
            startBoundVM { [weak self] result in
                guard let self, self.operation == permit else { return }
                self.finishOperation(permit)
                restarted?(result.mapError { error in
                    error is GuestStartupTimeout ? error : BoundNodeStartupError(cause: error)
                })
            }
        } catch {
            finishOperation(permit)
            restarted?(.failure(error))
        }
    }

    private func persistNodeBinding(secret: ProxySecret, node: NodeSpec, probe: ProxyProbe.Result?, owner: OperationPermit) throws {
        try store.ensureLayout()
        var updated = config
        updated.network = .fixedNode
        updated.proxy = AccountStore.proxyBlock(id: id, node: node, secret: secret)
        updated.lastProbe = probe.map {
            .init(ip: $0.ip, location: $0.location, isp: $0.isp, latencyMs: $0.latencyMs, checkedAt: Date(),
                  timezone: $0.timezone)
        }
        let committed: AccountConfig
        do {
            committed = try store.bindFixedNode(updated, secret: secret, owner: owner)
        } catch {
            if let recovered = try store.recoverAccount(id, owner: owner), recovered.generation > config.generation {
                committed = recovered
            } else {
                throw error
            }
        }
        if mode == .hostDirect, vm == nil, vmState == .stopped {
            store.cleanupStaleNATMarker(id)
        }
        bindingRetry = nil
        liveProbe = nil
        markNodeReplaced()
        config = committed
    }

    /// Background exit-IP check cadence (15 min). Live loss revocation is handled on demand by
    /// the Rust gateway, so this timer only guards against silent exit-IP drift without hammering
    /// third-party IP lookup APIs.
    nonisolated static let periodicRecheckInterval: TimeInterval = 900

    func recordProbe(_ p: ProxyProbe.Result) {
        guard !admissionClosed else { return }
        let persistedForSameIP = config.lastProbe?.ip == p.ip ? config.lastProbe?.timezone : nil
        let effectiveTimezone = GeoTimeZone.validated(p.timezone) ?? persistedForSameIP
        let next = AccountConfig.Probe(
            ip: p.ip,
            location: p.location,
            isp: p.isp,
            latencyMs: p.latencyMs,
            checkedAt: Date(),
            timezone: effectiveTimezone
        )
        liveProbe = next
        let metadataChanged = config.lastProbe?.ip != next.ip
            || config.lastProbe?.location != next.location
            || config.lastProbe?.isp != next.isp
            || config.lastProbe?.timezone != next.timezone
        if metadataChanged {
            var updated = config
            updated.lastProbe = next
            if let saved = try? store.save(updated, owner: operation) { config = saved }
        }
        syncGuestGeo()
    }

    /// 检测 button and periodic exit-IP check: probe through the live upstream.
    func recheck(trigger: RecheckTrigger = .manual, completion: ((String?) -> Void)? = nil) {
        guard let ep = upstream, vmState == .running else { completion?("未联网"); return }
        hasNetworkActivity = true
        if let previous = recheckProbeID {
            recheckProbeID = nil
            probeTracker.cancel(previous)
        }
        let gen = netGeneration, expected = config.lastProbe?.ip
        let helper = resolvedProbeHelper
        let token = ProxyProbe.Cancellation(sigkillGrace: resolvedProbeSigkillGrace)
        let probeID = probeTracker.register(token)
        recheckProbeID = probeID
        let tracker = probeTracker
        let request = UUID()
        recheckRequest = request
        checking = true
        probeQueue.async { [weak self] in
            let r = Result { try ProxyProbe(proxy: ep.probeEndpoint).run(helper: helper, cancellation: token) }
            // Unregister and snapshot cancellation before hopping to main so `clearRecheck()` cannot
            // retroactively cancel our already-completed probe token and discard a valid result.
            tracker.unregister(probeID)
            let wasCancelled = token.isCancelled
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.recheckRequest == request else { completion?("检测已取消"); return }
                self.recheckProbeID = nil
                self.clearRecheck()
                guard self.netGeneration == gen, !wasCancelled else { completion?("检测已取消"); return }
                switch RecheckPolicy.decide(trigger: trigger, expectedIP: expected, outcome: r) {
                case .record(let p):
                    self.recordProbe(p)
                    completion?(nil)
                case .confirmExitChange(let exp, let obs):
                    self.requireExitConfirmation(expected: exp, observed: obs)
                    completion?(self.lastError)
                case .holdForUser(let reason):
                    self.networkLog.record(.recheckNeedsAction)
                    self.lastError = "检测失败：\(reason)"
                    self.holdForUser = true
                    self.reconnecting = false
                    self.pauseNetwork()
                    completion?(self.lastError)
                case .reconnect(let reason):
                    switch trigger {
                    case .manual: self.networkLog.record(.manualRecheckFailed)
                    case .periodic: self.networkLog.record(.periodicRecheckFailed)
                    }
                    self.lastError = "检测失败：\(reason)"
                    self.scheduleReconnect(reason: reason)
                    completion?(self.lastError)
                case .ignoreTransientFailure:
                    self.networkLog.record(.periodicRecheckFailed)
                    completion?(nil)
                }
            }
        }
    }

    private func clearRecheck() {
        recheckRequest = nil
        if let id = recheckProbeID {
            recheckProbeID = nil
            probeTracker.cancel(id)
        }
        if checking { checking = false }
    }

    private func startTimers() {
        healthTimer?.invalidate(); healthTimer = nil
        statusTimer?.invalidate(); statusTimer = nil
        healthTimer = mainTimer(withTimeInterval: Self.periodicRecheckInterval, repeats: true) { [weak self] _ in
            guard let self, self.netConnected, !self.checking else { return }
            self.recheck(trigger: .periodic)
        }
        statusTimer = mainTimer(withTimeInterval: 90, repeats: true) { [weak self] _ in self?.refreshClaudeStatus() }
    }

    #if DEBUG
    private(set) var isUIPreviewAccount = false
    private(set) var isShowcasePreviewAccount = false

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

    static func claudeStatusErrorMessage(attempt: Int, error: Error) -> String? {
        if attempt >= 8 {
            return "暂时无法读取登录状态，请切换页面重试或重启环境"
        }
        if attempt >= 4 {
            let reason = UserErrorFormatter.summary(error)
            return "暂时无法读取登录状态（\(reason)），稍后自动重试"
        }
        return nil
    }

    /// Manually resets retry exhaustion and re-probes Claude login status.
    func retryClaudeStatus() {
        claudeRetry = 0
        claudeStatusError = nil
        refreshClaudeStatus()
    }

    /// Reads login + quota; retries quickly while booting so the overview never sits on
    /// 「正在读取登录状态…」 for minutes, and surfaces a clear message if guestd can't answer.
    func refreshClaudeStatus() {
        #if DEBUG
        if isUIPreviewAccount, claude != nil { return }
        #endif
        guard guest.isConnected else { return }
        guest.send(.claudeStatus, timeout: 8) { [weak self] r in
            guard let self else { return }
            switch r {
            case .success(let body):
                self.claude = ClaudeStatus(body: body)
                self.claudeStatusError = nil
                self.claudeRetry = 0
            case .failure(let e):
                self.claudeRetry += 1
                if let msg = Self.claudeStatusErrorMessage(attempt: self.claudeRetry, error: e) {
                    self.claudeStatusError = msg
                }
                if self.claudeRetry < 8 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        guard let self, self.vmState == .running, self.claude == nil else { return }
                        self.refreshClaudeStatus()
                    }
                }
            }
        }
    }

    // MARK: folders

    var hasActiveTerminalSessions: Bool {
        vmState == .running && (terminal.isLive || externalSessions > 0)
    }

    @discardableResult
    func rename(to rawDisplayName: String) throws -> AccountConfig {
        if let refusal = powerControl.renameRefusal { throw RuntimeError(refusal) }
        let committed = try store.rename(config, to: rawDisplayName)
        config = committed
        return committed
    }

    func setSamePath(_ enabled: Bool) throws {
        if let refusal = lifecycleRefusal { throw RuntimeError(refusal) }
        guard config.samePath != enabled else { return }
        if enabled, let issue = SamePathPolicy.validate(folders: config.sharedFolders) { throw issue }
        var updated = config
        updated.samePath = enabled
        config = try store.save(updated)
        if vmState == .running { shareFence.remount(detachSamePath: !enabled) }
    }

    func isSamePathMounted(_ name: String) -> Bool {
        config.samePath && shareFence.committed?.samePathShares.contains(name) == true
    }

    func samePathError(for name: String) -> String? {
        guard config.samePath, vmState == .running else { return nil }
        if let peer = shareFence.peer, !peer.supportsSamePath { return "当前环境不支持「保持相同路径」" }
        return shareFence.committed?.samePathErrors[name]
    }

    /// Why a shared folder can't be entered right now, worded as its overview row; nil when usable.
    enum FolderUnavailable: Equatable {
        case missing
        case needsReauthorization(String)
        case samePathPending(String?)
        case notMounted

        var label: String {
            switch self {
            case .missing: "已不存在"
            case .needsReauthorization: "需重新授权"
            case .samePathPending: "同路径未就绪"
            case .notMounted: "未就绪"
            }
        }

        var detail: String? {
            switch self {
            case .missing: nil
            case .notMounted: "本次启动时文件夹不在原位置，重启环境后可用"
            case .needsReauthorization(let reason): reason
            case .samePathPending(let reason): reason
            }
        }
    }

    #if DEBUG
    func setMountedSharesForTests(_ names: Set<String>?) { mountedShares = names }
    #endif

    func folderUnavailable(_ folder: AccountConfig.SharedFolder) -> FolderUnavailable? {
        if !FileManager.default.fileExists(atPath: folder.hostPath) { return .missing }
        if let issue = folderIssues[folder.id] { return .needsReauthorization(issue) }
        if let mountedShares, !mountedShares.contains(folder.shareName) { return .notMounted }
        if config.samePath, !isSamePathMounted(folder.shareName) { return .samePathPending(samePathError(for: folder.shareName)) }
        return nil
    }

    /// Adds the directory the user approved (`snap`, captured when the prompt was shown). It is
    /// re-resolved now: if the path was swapped or re-pointed in between, the add is refused.
    func addFolder(_ snap: FolderSnapshot, sensitiveAck: Bool = false, alias: String? = nil) throws -> AccountConfig.SharedFolder {
        if config.samePath, let issue = SamePathPolicy.validateCandidate(snap.realPath, existing: config.sharedFolders) {
            throw issue
        }
        let fresh = try FolderPolicy.revalidate(snap, allowWarning: sensitiveAck, dataRoot: paths.root.path)
        let folder = FolderPolicy.makeFolder(fresh, existing: config.sharedFolders, sensitiveAck: sensitiveAck, alias: alias,
                                              root: config.shareRoot)
        try setFolders(config.sharedFolders + [folder])
        return folder
    }

    func setFolders(_ folders: [AccountConfig.SharedFolder]) throws {
        if let refusal = lifecycleRefusal { throw RuntimeError(refusal) }
        let existingByID = Dictionary(config.sharedFolders.map { ($0.id, $0.shareName.lowercased()) },
                                      uniquingKeysWith: { first, _ in first })
        var seenIDs: Set<String> = []
        var seenNames: [String: Bool] = [:]
        for f in folders {
            guard seenIDs.insert(f.id).inserted else {
                throw RuntimeError("共享文件夹列表包含重复项")
            }
            let key = f.shareName.lowercased()
            let isUnchangedExisting = existingByID[f.id] == key
            if let allExistingSoFar = seenNames[key] {
                // Keep pre-existing legacy case-duplicate pairs passable so unrelated removals
                // still succeed, while rejecting duplicates introduced by new or renamed entries.
                guard allExistingSoFar && isUnchangedExisting else {
                    throw RuntimeError("共享文件夹名称重复：\(f.shareName)")
                }
            } else {
                seenNames[key] = isUnchangedExisting
            }
        }
        if config.samePath, let issue = SamePathPolicy.validate(folders: folders) { throw issue }
        // Save-time check for every folder this call introduces (adds and undo-restores).
        let known = Set(config.sharedFolders.map(\.id))
        for f in folders where !known.contains(f.id) { _ = try FolderPolicy.verify(f, dataRoot: paths.root.path) }
        var c = config
        c.sharedFolders = folders
        config = try store.save(c)
        folderIssues = folderIssues.filter { id, _ in folders.contains { $0.id == id } }
        if !folders.isEmpty && !restoredFolderNames.isEmpty {
            store.clearRestoredFolderNames(id)
            restoredFolderNames = []
        }
        if vmState == .running { shareFence.remount() }
    }

    func attachTransferShare(_ dir: URL?, readOnly: Bool) async throws {
        if dir != nil, !readOnly, let operation, operation.kind == .exportBackup,
           activeBootNetworkOverride == nil, !desktopApps.backupProofStillBound(operation) {
            throw DesktopAppError.stopUnverified
        }
        transferShare = dir.map { ($0, readOnly) }
        guard vmState == .running else {
            if dir == nil { return }
            throw RuntimeError("环境未运行，无法挂载备份目录")
        }
        let wanted = shareFence.remount()
        let settled = await shareFence.wait {
            self.shareFence.settledRevision == wanted || self.shareFence.failedRevision == wanted
        }
        guard settled, shareFence.settledRevision == wanted else { throw RuntimeError("备份共享目录未就绪") }
    }

    /// Runs on the same actor as the fence, between begin acknowledgement and commit.
    private func shareSnapshot(replace: Bool) -> [GuestProtocol.ExpectedShare]? {
        lastShareMountError = nil
        guard vmState == .running, let dev = vm?.directorySharingDevices.lazy.compactMap({ $0 as? VZVirtioFileSystemDevice })
            .first(where: { $0.tag == VMFactory.shareTag }) else { return nil }
        if replace {
            if transferShare?.readOnly == false, let operation, operation.kind == .exportBackup,
               activeBootNetworkOverride == nil, !desktopApps.backupProofStillBound(operation) { return nil }
            let extra = transferShare.map {
                [AccountBackupCoordinator.transferShareName: VZSharedDirectory(url: $0.url, readOnly: $0.readOnly)]
            } ?? [:]
            for _ in 0..<3 {
                let share = VMFactory.share(for: config.sharedFolders, dataRoot: paths.root.path, extra: extra)
                if shareFence.peer?.supportsFence == true && !recordDistinctBirths(for: share.namedPins) { return nil }
                dev.share = share.share
                folderPins = share.namedPins
                noteFolderRejections(share.rejected)
                if pinsStillShareable { break }
            }
            if !pinsStillShareable {
                dev.share = VZMultipleDirectoryShare(directories: [:])
                folderPins = [:]
                let message = "共享文件夹在挂载过程中反复被替换或移动，已暂停全部文件夹共享，请检查后重新授权。"
                lastShareMountError = message
                lastError = message
                if transferShare != nil { return nil }
            }
        }
        guard pinsStillShareable else {
            shareFence.remount()
            return nil
        }
        if shareFence.peer?.supportsFence != true { return [] }
        guard let expected = Self.expectedShares(for: folderPins, replaced: replace) else {
            let message = "当前共享目录所在文件系统不支持安全共享校验（缺少文件创建时间），请改用 APFS 本地目录。"
            lastShareMountError = message
            lastError = message
            return nil
        }
        return expected
    }

    private struct ShareBirth: Hashable {
        let seconds: Int64
        let nanoseconds: UInt32

        init?(pin: PinnedFolder) {
            var st = stat()
            guard fstat(pin.fd, &st) == 0, let nanos = UInt32(exactly: st.st_birthtimespec.tv_nsec),
                  st.st_birthtimespec.tv_sec != 0 || nanos != 0 else { return nil }
            seconds = Int64(st.st_birthtimespec.tv_sec)
            nanoseconds = nanos
        }
    }

    /// A new FUSE inode plus an equal birth time cannot distinguish two different host
    /// directories. Retain all candidates until a commit proves which replacement took effect.
    private func recordDistinctBirths(for replacement: [String: PinnedFolder]) -> Bool {
        var known = unconfirmedBirths
        for pins in [folderPins, replacement] {
            for (name, pin) in pins where replacement[name] != nil {
                guard let birth = ShareBirth(pin: pin),
                      known[name]?[birth] == nil || known[name]?[birth] == pin.identity else {
                    let message = "无法确认同名共享目录的身份，请为新目录使用其他共享名称。"
                    lastShareMountError = message
                    lastError = message
                    return false
                }
                known[name, default: [:]][birth] = pin.identity
            }
        }
        unconfirmedBirths = known
        return true
    }

    static func expectedShares(for pins: [String: PinnedFolder], replaced: Bool) -> [GuestProtocol.ExpectedShare]? {
        var result: [GuestProtocol.ExpectedShare] = []
        for (name, pin) in pins.sorted(by: { $0.key < $1.key }) where name != AttachCwd.reservedShare {
            guard let birth = ShareBirth(pin: pin) else { return nil }
            result.append(.init(shareName: name, requireNewInode: replaced,
                                expectedBirthSeconds: birth.seconds, expectedBirthNanoseconds: birth.nanoseconds))
        }
        return result
    }

    private var pinsStillShareable: Bool {
        folderPins.values.allSatisfy { $0.isStillShareable(dataRoot: paths.root.path) }
    }

    func isMountedShare(_ name: String, matching root: FolderSnapshot) -> Bool {
        guard let pin = folderPins[name] else { return false }
        return pin.identity == root.identity && pin.path.utf8.elementsEqual(root.realPath.utf8)
            && pin.isStillShareable(dataRoot: paths.root.path)
    }

    private func recheckMountedFolders() {
        if !pinsStillShareable { shareFence.remount() }
    }

    private func noteFolderRejections(_ rejected: VMFactory.Rejected) {
        folderIssues = Dictionary(rejected.map { ($0.folder.id, $0.reason) }, uniquingKeysWith: { a, _ in a })
        if let first = rejected.first { lastError = first.reason }
    }

    // MARK: browser view

    var vmView: GuestDisplayView?


    func displayView() -> GuestDisplayView {
        let visibleVM = lifecycleRefusal == nil ? vm : nil
        if let v = vmView { v.setGuestMachine(visibleVM); return v }
        let v = GuestDisplayView(runtime: self)
        v.setGuestMachine(visibleVM)
        vmView = v
        return v
    }

    // MARK: control-socket sessions

    func externalSessionOpened() { externalSessions += 1 }
    func externalSessionClosed() { externalSessions = max(0, externalSessions - 1) }

    /// Active terminal work that a shutdown would kill (design: confirm before 关机).
    var hasActiveTerminal: Bool { terminal.isLive || terminal.connecting || externalSessions > 0 }
}

extension AccountRuntime {
    func resetDisks(owner: OperationPermit) async throws {
        try requireStopped(owner)
        let store = self.store, id = self.id
        let generation = config.generation
        let result: (AccountConfig?, Error?) = await Task.detached(priority: .userInitiated) {
            do {
                return (try store.reset(id, owner: owner), nil)
            } catch let resetError {
                do {
                    let recovered = try store.recoverAccount(id, owner: owner)
                    return (recovered, recovered.map { $0.generation > generation } == true ? nil : resetError)
                } catch {
                    return (nil, error)
                }
            }
        }.value
        try requireStopped(owner)
        desktopApps.refreshRegistration()
        if let updated = result.0 {
            config = updated
            systemUpgradeSkip = nil
            upgradeRetryLock = nil
            upgradeModifiedPaths = []
            refreshRestoreMarkers()
        }
        if let error = result.1 { throw error }
    }
}

/// Real pixels for the VZ scanout and the 1x / 2x scale handed to the guest.
enum DisplayMetrics {
    static func scale(of screen: NSScreen?) -> Int {
        ((screen ?? NSScreen.main)?.backingScaleFactor ?? 2) >= 1.5 ? 2 : 1
    }

    /// The screen's size in physical pixels (VZ then follows the window via automaticallyReconfiguresDisplay).
    static func initialPixels(screen: NSScreen?) -> CGSize {
        guard let s = screen ?? NSScreen.main else { return CGSize(width: 2560, height: 1600) }
        return pixels(points: s.frame.size, scale: s.backingScaleFactor)
    }

    static func pixels(points: CGSize, scale: CGFloat) -> CGSize {
        let k = max(1, scale)
        return CGSize(width: max(1024, (points.width * k).rounded()), height: max(640, (points.height * k).rounded()))
    }
}

struct RuntimeError: Error, CustomStringConvertible, LocalizedError {
    let description: String
    init(_ d: String) { description = d }
    var errorDescription: String? { description }
}

import AppKit
import CCHCore
import CCHGateway
import Combine
import Foundation
@preconcurrency import Virtualization

/// One account: VM + in-process gateway + Xray upstream + guest control channel.
///
/// Network invariant (`fixed_node` / `offline`): the guest's only NIC is the gateway; the gateway
/// starts paused and is only pointed at the account's own upstream. Any failure → `pause()` and retry
/// the same node. There is no code path that hands the guest any other route. `offline` never arms it.
/// Only an explicit `host_direct` account boots with a VZNAT NIC instead (VMFactory), and upgrading it
/// to `fixed_node` restarts the VM.
@MainActor
final class AccountRuntime: NSObject, ObservableObject, Identifiable, VZVirtualMachineDelegate {
    enum VMState: Equatable { case stopped, starting, running, stopping }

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

    @Published var config: AccountConfig
    @Published private(set) var vmState: VMState = .stopped
    @Published private(set) var netConnected = false
    @Published private(set) var retryCount = 0
    @Published private(set) var reconnecting = false
    @Published var bootText: String?
    @Published private(set) var guiReady = false
    @Published private(set) var claude: ClaudeStatus?
    @Published var lastError: String?
    @Published private(set) var externalSessions = 0
    @Published private(set) var checking = false
    /// Shared folders refused at the last boot / hot-mount (folder id → reason); need re-authorization.
    @Published private(set) var folderIssues: [String: String] = [:]
    /// Open fds of the folders currently shared with the VM (see VMFactory.share).
    private var folderPins: [PinnedFolder] = []
    /// `claude_status` could not be read after retries (guestd slow / claude missing).
    @Published private(set) var claudeStatusError: String?
    /// The network mode the live VM was built with (nil while stopped). Differs from `config.network`
    /// only between saving a host_direct → fixed_node upgrade and the restart.
    @Published private(set) var bootedMode: NetworkMode?

    /// Whether this guestd accepts `scroll` (uinput hi-res wheel); `.fallback` maps to wheel lines.
    enum ScrollSupport { case unknown, uinput, fallback }
    var guestScroll: ScrollSupport = .unknown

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
    var isTwoHop: Bool { config.proxy?.mode == "two_hop" }

    let paths: CCHPaths
    private let store: AccountStore
    let legacyClipboardDisabled: Bool
    var clipboardSyncEnabled: Bool { config.clipboardSync && !legacyClipboardDisabled }
    private(set) var vm: VZVirtualMachine?
    private var gateway: Gateway?
    private var xray: XraySupervisor
    private var upstream: UpstreamEndpoint?
    private let netQueue = DispatchQueue(label: "cchouse.net")
    /// Arming gate for the gateway: closed the instant we enter `.stopping` (see NetGate).
    private let netGate = NetGate()
    private var netGeneration: Int { netGate.current }
    private var claudeRetry = 0
    private var healthTimer: Timer?
    private var statusTimer: Timer?
    private var startWaiters: [(Result<Void, Error>) -> Void] = []
    private var acceptIPChange = false
    /// Set when the exit IP changed: stay paused until the user explicitly retries.
    private var holdForUser = false
    /// Which gateway callbacks belong to the current upstream (see GatewayArming).
    private var arming = GatewayArming()
    let guest = GuestChannel()
    lazy var terminal = TerminalSession(runtime: self)
    /// Dedicated `claude` PTY for 「在终端中登录」 while `terminal` is busy (Issue #17): the login never
    /// types into the main terminal's foreground program. Shown in place of `terminal` while set.
    @Published private(set) var loginTerminal: TerminalSession?

    /// Called with OAuth URLs and guest clipboard changes; wired by AppModel.
    var onGuestEvent: ((AccountRuntime, GuestProtocol.Event) -> Void)?

    init(config: AccountConfig, store: AccountStore, legacyClipboardDisabled: Bool = false) {
        self.config = config
        self.id = config.id
        self.store = store
        self.legacyClipboardDisabled = legacyClipboardDisabled
        self.paths = store.paths
        self.xray = XraySupervisor(logURL: store.paths.logsDir(config.id).appendingPathComponent("xray.log"),
                                   pidfile: XraySupervisor.pidfile(runDir: store.paths.runDir, owner: config.id.rawValue))
        super.init()
        guest.onEvent = { [weak self] e in
            guard let self, self.vmState == .running else { return }
            if case .guiReady = e { self.guiReady = true; self.bootText = nil; self.flushStartWaiters(.success(())) }
            if case .clipboardChanged(let t) = e { self.flushClipboardWaiters(t) }
            self.onGuestEvent?(self, e)
        }
        guest.onConnected = { [weak self] in
            guard self?.vmState == .running else { return }
            self?.guestScroll = .unknown // a new guestd may (not) have the uinput op
            self?.claudeRetry = 0
            self?.syncGuestClock()
            self?.sendDisplayScale()
            self?.refreshClaudeStatus()
            self?.guest.send(.ping) { r in
                guard self?.vmState == .running, case .success(let body) = r else { return }
                // guestd answers: the environment (PTY, control) is usable; don't make callers wait for X11.
                self?.flushStartWaiters(.success(()))
                if body["gui_ready"]?.bool == true { self?.guiReady = true; self?.bootText = nil }
            }
        }
    }

    // MARK: lifecycle

    /// Boots the VM (idempotent). `completion` fires when the guest GUI is ready or start failed.
    func start(displayPixels: CGSize? = nil, bootText bootLabel: String? = nil,
               completion: ((Result<Void, Error>) -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        if let refusal = lifecycleRefusal {
            completion?(.failure(RuntimeError(refusal)))
            return
        }
        if let completion {
            if vmState == .running && guiReady { completion(.success(())); return }
            startWaiters.append(completion)
        }
        guard vmState == .stopped else { return }
        lastError = nil
        let mode = config.network
        do {
            var secret: ProxySecret?
            if mode == .fixedNode {
                guard let s = try store.secrets.load(id) else { throw RuntimeError("没有找到该账号的节点信息（\(store.secrets.kind.label)），请重新「更换」节点") }
                secret = s
            }
            try FileManager.default.createDirectory(at: paths.logsDir(id), withIntermediateDirectories: true)
            // A stable per-account machine identity; configs written without one get it on first boot.
            if Data(base64Encoded: config.machineIdB64).flatMap(VZGenericMachineIdentifier.init(dataRepresentation:)) == nil {
                config.machineIdB64 = VZGenericMachineIdentifier().dataRepresentation.base64EncodedString()
                try store.save(config)
            }
            // fixed_node and offline: the paused gateway is the only NIC (offline simply never arms it).
            let gw: Gateway? = mode == .hostDirect ? nil : try Gateway { [weak self] state, epoch in
                MainActor.assumeIsolated { self?.gatewayStateChanged(state, epoch: epoch) }
            }
            let built = try VMFactory.make(.init(config: config, paths: paths, network: mode, gatewayFD: gw?.guestFD,
                                                 displayPixels: displayPixels ?? DisplayMetrics.initialPixels(screen: vmView?.window?.screen),
                                                 consoleLog: paths.logsDir(id).appendingPathComponent("console.log")))
            noteFolderRejections(built.rejected)
            folderPins = built.pins
            let machine = VZVirtualMachine(configuration: built.config)
            machine.delegate = self
            gateway = gw
            vm = machine
            bootedMode = mode
            vmState = .starting
            netGate.open()
            guiReady = false
            claude = nil
            claudeStatusError = nil
            bootText = bootLabel ?? "正在启动 \(config.displayName)…"
            retryCount = 0
            if let secret { connectNetwork(secret: secret, userInitiated: false) }
            machine.start { [weak self] r in
                // In particular a host_direct VM can finish starting after a fixed_node upgrade
                // closed its lifecycle. Only its original .starting state may publish readiness.
                let succeeded: Bool
                if case .success = r { succeeded = true } else { succeeded = false }
                var state = self?.vmState ?? .stopped
                let action = Self.settleStart(&state, isCurrent: self?.vm === machine, succeeded: succeeded)
                switch action {
                case .run:
                    guard let self else { return }
                    self.vmState = state
                    self.recheckMountedFolders() // VZ has opened the paths now: confirm they were still ours
                    self.guest.attach(to: machine)
                    self.startTimers()
                    // Readiness normally arrives when guestd answers; don't hang forever if it is absent.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                        guard let self, self.vm === machine, self.vmState == .running, !self.guiReady else { return }
                        self.bootText = nil
                        self.flushStartWaiters(.success(()))
                    }
                case .finishStop:
                    self?.finishStopping(machine)
                case .startFailed:
                    if case .failure(let e) = r { self?.teardown(error: e.localizedDescription) }
                case .stopDetached:
                    if machine.canStop { machine.stop { _ in } }
                case .discard:
                    break
                }
            }
        } catch {
            teardown(error: "\(error)")
        }
    }

    /// Graceful ACPI shutdown, then hard stop after a grace period.
    /// `completion` fires once the VM is really torn down (also when called again while already stopping).
    /// Refused (false, `completion` never fires) while 升级环境 owns the VM, unless `force` (app quit:
    /// the persisted upgrade mark rolls the account back at next launch).
    @discardableResult
    func stop(force: Bool = false, completion: (() -> Void)? = nil) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        if !force, upgrading != nil, !upgradeCall { return false }
        if vmState == .stopping { if let completion { stopWaiters.append(completion) }; return true }
        var next = vmState
        guard let machine = vm, let disposition = Self.beginStopping(&next) else { completion?(); return true }
        if let completion { stopWaiters.append(completion) }
        vmState = next
        // Close the arming gate *before* pausing: an in-flight probe/set_proxy either already finished
        // (and this pause revokes it) or is refused. Nothing re-arms during the grace period.
        netGate.close()
        pauseNetwork()
        closeTerminals()
        // VZ cannot stop a machine during its start operation. The start callback above owns its
        // cancellation and retains the instance until it can stop or has failed to start.
        if disposition == .waitForStart { return true }
        if machine.canRequestStop {
            try? machine.requestStop()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            self?.finishStopping(machine)
        }
        return true
    }

    private func finishStopping(_ machine: VZVirtualMachine) {
        guard vm === machine, vmState == .stopping else { return }
        switch machine.state {
        case .stopped, .error:
            teardown(error: nil)
        default:
            if machine.canStop {
                nonisolated(unsafe) let target = machine
                machine.stop { [weak self] error in
                    let failed = error != nil
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.vm === target, self.vmState == .stopping else { return }
                            if !failed { self.teardown(error: nil) }
                            else { self.retryStopping(target) }
                        }
                    }
                }
            } else {
                retryStopping(machine)
            }
        }
    }

    private func retryStopping(_ machine: VZVirtualMachine) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.finishStopping(machine) }
    }
    /// Callers of `stop` waiting for the teardown of the current VM.
    private var stopWaiters: [() -> Void] = []

    func restart() {
        guard lifecycleRefusal == nil else { return }
        stop { [weak self] in self?.start() }
    }

    /// Why start / stop / restart / node changes are refused right now (nil: allowed). While 升级环境
    /// runs only the migration itself (`upgradeCall`) drives the VM; after a failed rollback the account
    /// stays blocked until the next launch retries the recovery.
    var lifecycleRefusal: String? {
        if let lifecycleBlock { return lifecycleBlock }
        if upgrading != nil && !upgradeCall { return "正在升级环境，请等待完成后再操作" }
        return nil
    }
    /// Set when an upgrade rollback failed (the disk under the account is not trustworthy).
    private(set) var lifecycleBlock: String?
    /// True only while an UpgradeHost method is calling into start / stop.
    private var upgradeCall = false

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        let which = ObjectIdentifier(virtualMachine)
        Task { @MainActor [self] in
            guard isCurrent(which) else { return }
            teardown(error: nil)
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        let which = ObjectIdentifier(virtualMachine)
        let message = "账号环境异常停止：\(error.localizedDescription)"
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
    private func teardown(error: String?) {
        healthTimer?.invalidate(); statusTimer?.invalidate()
        guest.close()
        closeTerminals()
        netGate.close()
        vm = nil
        folderPins = []
        vmView?.virtualMachine = nil
        let gw = gateway, x = xray
        gateway = nil
        upstream = nil
        netQueue.async { gw?.stop(); x.stop() }
        vmState = .stopped
        bootedMode = nil
        netConnected = false
        reconnecting = false
        arming.reset()
        bootText = nil
        guiReady = false
        // Per-boot network decisions never carry over: a new boot reconnects and re-checks the exit IP.
        holdForUser = false
        acceptIPChange = false
        if let error { lastError = error }
        flushStartWaiters(error.map { .failure(RuntimeError($0)) } ?? .failure(RuntimeError("已关机")))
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

    // MARK: host network changes

    /// The Mac switched network path (Wi-Fi ↔ wired, new interface): a running fixed-node account
    /// re-renders its Xray config and reconnects through the same node. Never any other route;
    /// host_direct / offline are untouched. A hold for the user (exit IP changed) is respected.
    func hostNetworkChanged() {
        guard vmState == .running, mode == .fixedNode, bootedMode == .fixedNode, !holdForUser else { return }
        retryCount = 0
        reconnectNow(userInitiated: false)
    }

    private func flushStartWaiters(_ r: Result<Void, Error>) {
        let w = startWaiters
        startWaiters.removeAll()
        w.forEach { $0(r) }
    }

    // MARK: network (zero direct)

    private func gatewayStateChanged(_ state: Gateway.State, epoch: UInt64) {
        let connected = state == .connected
        if netConnected != connected { netConnected = connected }
        handle(arming.callback(state, epoch: epoch))
    }

    /// Acts on what the gateway said about the *current* upstream. A failure is reported whether it is
    /// the first probe after arming or a later loss, so the retry loop can never wait on a callback
    /// that already came and went.
    private func handle(_ verdict: GatewayArming.Verdict) {
        switch verdict {
        case .ignore: return
        case .connected:
            retryCount = 0
            reconnecting = false
            lastError = nil
        case .failed:
            guard vmState == .running || vmState == .starting else { return }
            netConnected = false
            lastError = Self.gatewayProbeFailure
            scheduleReconnect(reason: Self.gatewayProbeFailure)
        }
    }

    static let gatewayProbeFailure = "网关经节点的连通性检查未通过（探针超时或失败，可能是节点延迟过高或不可达），已暂停联网并自动重试。"

    /// Immediately revokes all guest flows. Never routes elsewhere.
    func pauseNetwork() {
        arming.reset()
        gateway?.pause()
        netConnected = false
    }

    private func connectNetwork(secret: ProxySecret, userInitiated: Bool) {
        guard vmState == .starting || vmState == .running, bootedMode != .hostDirect, let gw = gateway else { return }
        let gen = netGate.advance()
        let gate = netGate
        let x = xray
        let helper = Helpers.nethelper
        reconnecting = true
        if userInitiated { acceptIPChange = true; holdForUser = false }
        let expectedIP = config.lastProbe?.ip
        x.onUnexpectedExit = { [weak self] code in
            gw.pause()
            DispatchQueue.main.async {
                guard let self, self.netGeneration == gen else { return }
                self.netConnected = false
                self.scheduleReconnect(reason: "xray 退出（\(code)）")
            }
        }
        netQueue.async { [weak self] in
            let outcome = Result { () throws -> (UpstreamEndpoint, ProxyProbe.Result) in
                let ep = try Upstream.start(secret, with: x)
                // Probe the exit (HTTPS via nethelper) and the gateway's DNS path through the same
                // upstream before any guest traffic flows.
                return (ep, try ProxyProbe(proxy: ep.probeEndpoint).run(helper: helper))
            }
            DispatchQueue.main.async {
                guard let self, self.netGeneration == gen else { return }
                switch outcome {
                case .failure(let e):
                    gw.pause()
                    self.lastError = "\(e)"
                    if let pe = e as? ProxyProbe.ProbeError, pe.needsUserAction {
                        // Retrying the same node cannot fix this (e.g. fake-ip DNS); wait for the user.
                        self.holdForUser = true
                        self.reconnecting = false
                        return
                    }
                    self.scheduleReconnect(reason: "\(e)")
                case .success(let (ep, probe)):
                    if let expectedIP, expectedIP != probe.ip, !self.acceptIPChange {
                        gw.pause()
                        self.lastError = "出口 IP 已变化（\(expectedIP) → \(probe.ip)），已暂停联网。确认无误后点「重试」。"
                        self.holdForUser = true
                        self.reconnecting = false
                        return
                    }
                    self.acceptIPChange = false
                    self.recordProbe(probe)
                    self.upstream = ep
                    // Hard check on the main actor, then the lock-held gate on the net queue.
                    guard self.vmState == .starting || self.vmState == .running else { gw.pause(); return }
                    self.netQueue.async {
                        do {
                            let epoch = try gate.arm(gen) {
                                try gw.setProxy(ipv4: ep.ipv4, port: ep.port, user: ep.user, pass: ep.pass)
                            }
                            DispatchQueue.main.async {
                                guard self.netGeneration == gen else { return }
                                // Waits for the gateway's first probe: `.connected` clears the error, a
                                // PAUSED for this epoch (even one that already arrived) schedules the retry.
                                self.handle(self.arming.armed(epoch))
                            }
                        } catch is NetGate.Revoked {
                            gw.pause() // superseded or stopping: never leave it armed
                        } catch {
                            gw.pause()
                            DispatchQueue.main.async {
                                guard self.netGeneration == gen else { return }
                                self.lastError = "\(error)"
                                self.scheduleReconnect(reason: "\(error)")
                            }
                        }
                    }
                }
            }
        }
    }

    private func scheduleReconnect(reason: String) {
        guard vmState == .running || vmState == .starting, !holdForUser else { return }
        pauseNetwork()
        reconnecting = true
        retryCount += 1
        let delay = min(pow(2, Double(min(retryCount, 5))), 30)
        let gen = netGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.netGeneration == gen, self.vmState == .running || self.vmState == .starting, !self.netConnected else { return }
            self.reconnectNow(userInitiated: false)
        }
    }

    /// 重试 button / retry loop: same node, fresh Xray, fresh credentials.
    func reconnectNow(userInitiated: Bool = true) {
        guard vmState == .running || vmState == .starting, mode == .fixedNode, bootedMode == .fixedNode else { return }
        if userInitiated { retryCount += 1; holdForUser = false }
        guard let secret = try? store.secrets.load(id) else { lastError = "没有找到该账号的节点信息（\(store.secrets.kind.label)）"; return }
        pauseNetwork()
        connectNetwork(secret: secret, userInitiated: userInitiated)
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

    /// Node set from the sheet (replace / configure / upgrade): persist, then reconnect.
    /// - fixed_node → fixed_node and offline → fixed_node: hot (atomic revoke via pause + set_proxy;
    ///   an offline VM already has the paused gateway as its only NIC).
    /// - host_direct → fixed_node: the NIC type changes, so the VM restarts; the lock is persisted first.
    /// The store refuses any other transition (one-way lock).
    /// `restarted` fires only for the host_direct upgrade, once the VM is back (or failed to boot).
    func applyNewNode(secret: ProxySecret, node: NodeSpec, probe: ProxyProbe.Result?,
                      restarted: ((Result<Void, Error>) -> Void)? = nil) throws {
        if let refusal = lifecycleRefusal { throw RuntimeError(refusal) }
        try store.ensureLayout()
        var c = config
        let from = c.network
        guard NetworkMode.canTransition(from: from, to: .fixedNode) else { throw AccountStore.StoreError.illegalTransition(from: from, to: .fixedNode) }
        c.network = .fixedNode
        c.proxy = AccountStore.proxyBlock(id: id, node: node, secret: secret)
        c.lastProbe = probe.map { .init(ip: $0.ip, location: $0.location, isp: $0.isp, latencyMs: $0.latencyMs, checkedAt: Date()) }
        try store.secrets.save(secret, for: id)
        do { try store.save(c) } catch {
            if from != .fixedNode { store.secrets.delete(id) } // no orphan secret for a non-fixed account
            throw error
        }
        config = c
        guard vmState == .running || vmState == .starting else { return }
        if bootedMode == .hostDirect {
            let label = "正在重启 \(c.displayName) 并锁定零直连…"
            bootText = label
            stop { [weak self] in self?.start(bootText: label, completion: restarted) }
            return
        }
        // offline → fixed_node: same single gateway NIC; from now on it is a fixed-node VM.
        if bootedMode == .offline { bootedMode = .fixedNode }
        pauseNetwork()
        retryCount = 0
        holdForUser = false
        connectNetwork(secret: secret, userInitiated: true)
    }

    private func recordProbe(_ p: ProxyProbe.Result) {
        config.lastProbe = .init(ip: p.ip, location: p.location, isp: p.isp, latencyMs: p.latencyMs, checkedAt: Date())
        try? store.save(config)
    }

    /// 检测 button and periodic health check: probe through the live upstream; failure pauses.
    func recheck(completion: ((String?) -> Void)? = nil) {
        guard let ep = upstream, vmState == .running else { completion?("未联网"); return }
        let gen = netGeneration, expected = config.lastProbe?.ip
        let helper = Helpers.nethelper
        checking = true
        netQueue.async { [weak self] in
            let r = Result { try ProxyProbe(proxy: ep.probeEndpoint).run(helper: helper) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.checking = false
                guard self.netGeneration == gen else { completion?(nil); return }
                switch r {
                case .success(let p) where expected == nil || expected == p.ip:
                    self.recordProbe(p)
                    completion?(nil)
                case .success(let p):
                    self.lastError = "出口 IP 已变化（\(expected ?? "?") → \(p.ip)），已暂停联网。确认无误后点「重试」。"
                    self.holdForUser = true
                    self.pauseNetwork()
                    completion?(self.lastError)
                case .failure(let e):
                    self.lastError = "检测失败：\(e)"
                    if let pe = e as? ProxyProbe.ProbeError, pe.needsUserAction {
                        self.holdForUser = true
                        self.pauseNetwork()
                    } else {
                        self.scheduleReconnect(reason: "\(e)")
                    }
                    completion?(self.lastError)
                }
            }
        }
    }

    private func startTimers() {
        healthTimer?.invalidate(); statusTimer?.invalidate()
        healthTimer = mainTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            guard let self, self.netConnected, !self.checking else { return }
            self.recheck()
        }
        statusTimer = mainTimer(withTimeInterval: 90, repeats: true) { [weak self] _ in self?.refreshClaudeStatus() }
    }

    /// Reads login + quota; retries quickly while booting so the overview never sits on
    /// 「正在读取登录状态…」 for minutes, and surfaces a clear message if guestd can't answer.
    func refreshClaudeStatus() {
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
                if self.claudeRetry >= 4 { self.claudeStatusError = "暂时无法读取登录状态（\(e)），稍后自动重试" }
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

    /// Adds the directory the user approved (`snap`, captured when the prompt was shown). It is
    /// re-resolved now: if the path was swapped or re-pointed in between, the add is refused.
    func addFolder(_ snap: FolderSnapshot, sensitiveAck: Bool = false, alias: String? = nil) throws -> AccountConfig.SharedFolder {
        let fresh = try FolderPolicy.revalidate(snap, allowWarning: sensitiveAck, dataRoot: paths.root.path)
        let folder = FolderPolicy.makeFolder(fresh, existing: config.sharedFolders, sensitiveAck: sensitiveAck, alias: alias,
                                              root: config.shareRoot)
        try setFolders(config.sharedFolders + [folder])
        return folder
    }

    func setFolders(_ folders: [AccountConfig.SharedFolder]) throws {
        // Save-time check for every folder this call introduces (adds and undo-restores).
        let known = Set(config.sharedFolders.map(\.id))
        for f in folders where !known.contains(f.id) { _ = try FolderPolicy.verify(f, dataRoot: paths.root.path) }
        var c = config
        c.sharedFolders = folders
        try store.save(c)
        config = c
        folderIssues = folderIssues.filter { id, _ in folders.contains { $0.id == id } }
        remount(folders)
    }

    /// Live update of the virtiofs share (re-pinned and re-verified inside); the guest re-reads after
    /// drop_caches. The new pins replace the old ones only after VZ has the new share.
    ///
    /// Same post-attach check as boot: once VZ holds the new share, every pin must still be in place
    /// (no rename / replace between `pin` and VZ opening the path). A moved folder triggers a rebuild,
    /// which re-pins and rejects it; if folders keep moving under us, sharing is cleared entirely
    /// rather than leaving VZ on an unverified path.
    private func remount(_ folders: [AccountConfig.SharedFolder], attempt: Int = 0) {
        guard let vm, let dev = vm.directorySharingDevices.lazy.compactMap({ $0 as? VZVirtioFileSystemDevice })
            .first(where: { $0.tag == VMFactory.shareTag }) else { return }
        let s = VMFactory.share(for: folders, dataRoot: paths.root.path)
        dev.share = withMigrationShare(s.share)
        folderPins = s.pins
        noteFolderRejections(s.rejected)
        if folderPins.contains(where: { !$0.isStillShareable(dataRoot: paths.root.path) }) {
            if attempt < 2 { return remount(config.sharedFolders, attempt: attempt + 1) }
            dev.share = VZMultipleDirectoryShare(directories: [:])
            folderPins = []
            lastError = "共享文件夹在挂载过程中反复被替换或移动，已暂停全部文件夹共享，请检查后重新授权。"
        }
        guest.send(.dropCaches)
    }

    /// Temporary `.cchouse-migrate` entry (accounts/<id>/.upgrade/, inside our own data root) while an
    /// upgrade moves the login state; never a user folder.
    private var migrationShare: URL?
    /// The restore phase only reads the backup: the guest gets the entry read-only.
    private var migrationShareReadOnly = false

    private func withMigrationShare(_ share: VZMultipleDirectoryShare) -> VZMultipleDirectoryShare {
        guard let dir = migrationShare else { return share }
        var dirs = share.directories
        dirs[UpgradeScripts.shareName] = VZSharedDirectory(url: dir, readOnly: migrationShareReadOnly)
        return VZMultipleDirectoryShare(directories: dirs)
    }

    /// If any pinned folder was renamed or replaced between verification and VZ attaching, rebuild the
    /// share without it (the rebuild re-pins and reports the folder as needing re-authorization).
    private func recheckMountedFolders() {
        guard folderPins.contains(where: { !$0.isStillShareable(dataRoot: paths.root.path) }) else { return }
        remount(config.sharedFolders)
    }

    private func noteFolderRejections(_ rejected: VMFactory.Rejected) {
        folderIssues = Dictionary(rejected.map { ($0.folder.id, $0.reason) }, uniquingKeysWith: { a, _ in a })
        if let first = rejected.first { lastError = first.reason }
    }

    func setClipboardSync(_ on: Bool) {
        guard !legacyClipboardDisabled else { return }
        var updated = config
        updated.clipboardSync = on
        if !on { config = updated }
        do {
            try store.save(updated)
            if on { config = updated }
        } catch { lastError = "无法保存剪贴板设置：\(error)" }
    }

    // MARK: browser view

    var vmView: GuestDisplayView?

    /// Set by AppModel while 升级环境 runs (UI shows progress, other actions wait).
    @Published var upgrading: UpgradeMigration.Phase?

    func displayView() -> GuestDisplayView {
        if let v = vmView { v.virtualMachine = vm; return v }
        let v = GuestDisplayView(runtime: self)
        v.virtualMachine = vm
        vmView = v
        return v
    }

    // MARK: control-socket sessions

    func externalSessionOpened() { externalSessions += 1 }
    func externalSessionClosed() { externalSessions = max(0, externalSessions - 1) }

    /// Active terminal work that a shutdown would kill (design: confirm before 关机).
    var hasActiveTerminal: Bool { terminal.isLive || loginTerminal?.isLive == true || externalSessions > 0 }

    // MARK: built-in terminals

    /// Stop / restart: the main terminal and any login session go together.
    func closeTerminals() {
        terminal.close()
        dismissLoginTerminal()
    }

    /// Opens (or reuses) the dedicated login session running `claude`. Never touches `terminal`.
    @discardableResult
    func startLoginTerminal(cwd: String?) -> TerminalSession {
        let session = loginTerminal ?? TerminalSession(runtime: self, command: ["claude"])
        loginTerminal = session
        if !session.isLive, !session.connecting { session.ensureOpen(cwd: cwd) }
        return session
    }

    /// 「返回原终端」: ends the login session; the main terminal keeps running untouched.
    func dismissLoginTerminal() {
        guard let session = loginTerminal else { return }
        loginTerminal = nil
        session.close()
    }

    /// The terminal tab opens whichever session it shows: the login session while set, else the main one.
    func ensureTerminalOpen(defaultCwd: String?) {
        if let login = loginTerminal {
            login.ensureOpen(cwd: login.cwd ?? defaultCwd)
        } else {
            terminal.ensureOpen(cwd: terminal.cwd ?? defaultCwd)
        }
    }
}

extension AccountRuntime: UpgradeHost {
    func upgradeEnsureRunning(_ done: @escaping (Error?) -> Void) {
        if vmState == .running && guest.isConnected { return done(nil) }
        upgradeCall = true
        defer { upgradeCall = false }
        if vmState == .stopping {
            stop { [weak self] in self?.upgradeEnsureRunning(done) }
            return
        }
        start(bootText: "正在启动 \(config.displayName)…") { r in
            if case .failure(let e) = r { done(e) } else { done(nil) }
        }
    }

    func upgradeAttach(_ dir: URL?, readOnly: Bool) {
        migrationShare = dir
        migrationShareReadOnly = readOnly
        remount(config.sharedFolders)
    }

    func upgradeExec(_ cmd: [String], timeout: TimeInterval, _ done: @escaping (Result<Int, Error>) -> Void) {
        guard let vm, vmState == .running else { return done(.failure(RuntimeError("账号环境未运行"))) }
        GuestExec.run(vm, cmd: cmd, timeout: timeout, done)
    }

    func upgradeStop(_ done: @escaping () -> Void) {
        upgradeCall = true
        defer { upgradeCall = false }
        stop(completion: done)
    }

    func upgradeAdopt(_ c: AccountConfig) { config = c }

    func upgradeBlock(_ reason: String) {
        lifecycleBlock = "该账号升级回滚失败，已停用：请重启 cchouse 让它再次尝试回滚"
        lastError = reason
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

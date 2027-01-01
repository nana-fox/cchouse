import AppKit
import CCHCore
import Foundation

/// Guest state belongs to one control attachment; sent generations survive reconnects to the same
/// guestd. All control requests are constructed from current intent on the same actor as permits.
@MainActor
final class AccountPlugins {
    private weak var runtime: AccountRuntime?
    private let gate: NetGate
    private let probeWindow: Duration
    private let baseRetryDelay: Duration
    private let maxRetryDelay: Duration
    private let maxConsecutiveFailures: Int
    let proxy: PluginLoopbackProxy
    private(set) var settings: AccountPluginSettings.ReadResult = .missing
    private var peer: GuestPluginProtocol.Peer?
    private var generationBoot: String?
    private var sent: UInt64 = 0
    private var snapshot: GuestPluginProtocol.Snapshot?
    private(set) var attachment = UUID()
    private(set) var editRevision = UUID()
    private var probeDeadline: ContinuousClock.Instant?
    private var reconcileTask: Task<Void, Never>?
    private var consecutiveReconcileFailures = 0
    private(set) var reconcileExhausted = false
    #if DEBUG
    private(set) var recordedRetryDelaysForTesting: [Duration] = []
    #endif
    private let commands = PluginCommandGeneration()
    private var portFailures: Set<String> = []
    private var artifactFailures: Set<String> = []
    private var credentials: [String: PluginCredential] = [:]
    private var lastPhase: [String: PluginPhase] = [:]
    private var admittedItems: [PluginLibrary.Entry] = []
    // Set before queuing any enabled item. A disconnect or guestd restart never erases it.
    private(set) var mayHaveStarted: Set<String> = []

    init(runtime: AccountRuntime, gate: NetGate, probeWindow: Duration = .seconds(6),
         baseRetryDelay: Duration = .milliseconds(500),
         maxRetryDelay: Duration = .seconds(8),
         maxConsecutiveFailures: Int = 6) {
        self.runtime = runtime
        self.gate = gate
        self.probeWindow = probeWindow
        self.baseRetryDelay = baseRetryDelay
        self.maxRetryDelay = maxRetryDelay
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.settings = AccountPluginSettings.read(runtime.id, in: runtime.paths)
        let proxy = PluginLoopbackProxy(changed: { [weak runtime] in
            Task { @MainActor [weak runtime] in runtime?.objectWillChange.send() }
        }) { [weak runtime] complete in
            guard let vm = runtime?.vm else { complete(nil); return }
            Vsock.connect(vm, port: VsockPort.plugin) { result in
                guard case .success(let connection) = result else { complete(nil); return }
                complete(.init(connection.fileDescriptor, release: { _ in connection.close() }))
            }
        }
        self.proxy = proxy
        gate.onRevocation { [weak proxy, weak runtime] in
            proxy?.setNetwork(nil)
            runtime?.probeTracker.cancelAll()
            Task { @MainActor [weak runtime] in runtime?.objectWillChange.send() }
        }
    }

    var startupBanned: Bool { runtime?.operation?.kind == .exportBackup }
    enum TrialReadiness {
        case ready(bootID: String)
        case unconfirmed
        case unsupported
    }

    var trialReadiness: TrialReadiness {
        // A new connection can already be writable while its first ping or host probe is pending.
        guard canStart, !startupBanned, let peer, peer.sweep != .sweeping, supportsGuest != nil else {
            return .unconfirmed
        }
        guard peer.supportsTrial else { return .unsupported }
        return peer.sweep == .clean ? .ready(bootID: peer.bootID) : .unconfirmed
    }

    var supportsGuest: Bool? {
        guard let peer else { return nil }
        return peer.host || probeDeadline == nil ? peer.host : nil
    }

    // An idle account has no reconciliation to refresh an early ping. Check once per manual
    // update, without enabling the service or sending an empty sync.
    func refreshIdleTrialProbe(for id: String) async throws {
        guard canStart, let runtime, runtime.operation == nil, runtime.pluginEdit == nil,
              runtime.guest.isConnected, runtime.readyVM != nil, let peer,
              peer.sweep == .sweeping || supportsGuest == nil,
              case .available(let config) = settings, config.plugins[id]?.enabled == false,
              sent == 0, eligible.isEmpty else { return }
        try await reping(deadline: .now.advanced(by: .seconds(1)))
    }

    private var canStart: Bool {
        guard let runtime else { return false }
        return runtime.vmState == .running && runtime.mode == .fixedNode && runtime.bootedMode == .fixedNode
            && runtime.config.proxy?.isPendingBinding != true && runtime.activeBootNetworkOverride == nil
            && runtime.pluginDeviceAttached && !runtime.pluginAdmissionClosed
            && runtime.operation?.kind != .delete && runtime.operation?.kind != .reset
    }

    private var library: PluginLibrary? { runtime?.store.pluginLibrary }

    private var eligible: [PluginLibrary.Entry] {
        guard canStart, case .available(let config) = settings, let library else { return [] }
        return library.plugins.filter { $0.state == .installed && config.plugins[$0.id]?.enabled == true }
            .sorted { $0.id < $1.id }
    }

    private func resetReconcileBackoff() {
        consecutiveReconcileFailures = 0
        reconcileExhausted = false
    }

    private func nextReconcileBackoff() -> Duration? {
        consecutiveReconcileFailures += 1
        guard consecutiveReconcileFailures < maxConsecutiveFailures else {
            reconcileExhausted = true
            runtime?.objectWillChange.send()
            return nil
        }
        let factor = 1 << min(consecutiveReconcileFailures - 1, 6)
        let delay = baseRetryDelay * factor
        let bounded = delay < maxRetryDelay ? delay : maxRetryDelay
        #if DEBUG
        recordedRetryDelaysForTesting.append(bounded)
        #endif
        return bounded
    }

    func configurationChanged() {
        resetReconcileBackoff()
        cancelUnsent()
        refreshListeners()
        queueReconcile()
    }

    func permissionChanged() {
        if !canStart { proxy.closeAll() }
        refreshForwarding()
        if startupBanned {
            resetReconcileBackoff()
            cancelUnsent()
        } else {
            configurationChanged()
        }
    }

    func beginVM() {
        disconnected()
        generationBoot = nil
        probeDeadline = nil
        sent = 0
        mayHaveStarted.removeAll()
    }

    func pluginEditBegan() {
        editRevision = UUID()
        resetReconcileBackoff()
        cancelUnsent()
        refreshForwarding()
        runtime?.objectWillChange.send()
    }

    private var consoleEntry: PluginLibrary.Entry?

    static func permitsConsole(id: String, source: PluginLibrary.Entry.Source, args: [String], dev: Bool) -> Bool {
        id == "magpie" && (source == .official || dev) && args.contains("--cch-console")
    }

    func refreshListeners() {
        guard let runtime else { return }
        settings = AccountPluginSettings.read(runtime.id, in: runtime.paths)
        let secrets = PluginSecrets(paths: runtime.paths)
        var routes: [String: PluginLoopbackProxy.Route] = [:]
        credentials.removeAll()
        if case .available(let config) = settings, let library {
            for entry in library.plugins where config.plugins[entry.id] != nil {
                if let secret = try? secrets.load(runtime.id, plugin: entry.id),
                   secret.accountInstanceUUID == config.accountInstanceUUID {
                    credentials[entry.id] = secret
                }
            }
        }
        let ports = eligible.isEmpty ? [:] : (try? secrets.portCounts())
        var conflicts = Set<String>()
        artifactFailures.removeAll()
        consoleEntry = nil
        for entry in eligible {
            guard let manifest = try? PluginArtifactStore.manifest(for: entry, in: runtime.paths) else {
                artifactFailures.insert(entry.id)
                continue
            }
            if Self.permitsConsole(id: entry.id, source: entry.source, args: manifest.args, dev: AppDelegate.isDevBuild()) {
                consoleEntry = entry
            }
            guard let secret = credentials[entry.id], let ports else { continue }
            guard ports[secret.hostPort] == 1 else { conflicts.insert(entry.id); continue }
            routes[entry.id] = .init(credential: secret, policy: manifest.http)
        }
        portFailures = conflicts.union(proxy.updateListeners(routes))
        refreshForwarding()
        runtime.objectWillChange.send()
    }

    private var readySession: GuestPluginProtocol.Snapshot? {
        guard let runtime, canStart, runtime.operation == nil, !startupBanned,
              peer?.host == true, let snapshot, snapshot.bootID == peer?.bootID, snapshot.ready else { return nil }
        return snapshot
    }

    /// The acknowledged generation may change without replacing an instance or cutting its streams.
    private func refreshForwarding() {
        guard let runtime, let snapshot = readySession else {
            let reason: PluginHTTP.Unavailable = runtime?.vmState != .running ? .stopped
                : (runtime?.operation != nil ? .switching : .inactive)
            proxy.setGuests([:], unavailable: reason)
            return
        }
        var guests: [String: PluginLoopbackProxy.GuestRoute] = [:]
        for entry in eligible where entry.id != runtime.pluginBeingEdited && admittedItems.contains(where: { $0.id == entry.id }) {
            guard let status = snapshot.results[entry.id], status.state == .running, let instance = status.instanceID
            else { continue }
            guests[entry.id] = .init(bootID: snapshot.bootID, instanceID: instance, generation: snapshot.generation)
        }
        proxy.setGuests(guests, switching: runtime.pluginBeingEdited)
    }

    /// The run switch may retain its last phase during an edit. Never reuse it for host routing.
    func runtimeAvailability(_ entry: PluginLibrary.Entry) -> PluginRuntimeAvailability {
        guard let runtime else { return .unavailable }
        switch runtime.vmState {
        case .stopped: return .stopped
        case .starting: return .starting
        case .stopping: return .stopping
        case .running: break
        }
        let id = entry.id
        if runtime.pluginAdmissionClosed || runtime.pluginBeingEdited == id || entry.state == .removing { return .stopping }
        if startupBanned || runtime.pluginNetworkPaused { return .paused }
        guard canStart, runtime.operation == nil, case .available(let config) = settings,
              config.plugins[id]?.enabled == true, supportsGuest != false else { return .unavailable }
        if portFailures.contains(id) { return .portInUse }
        if credentials[id] == nil || artifactFailures.contains(id) || snapshot?.results[id]?.state == .failed { return .failed }
        if snapshot == nil && reconcileExhausted { return .unavailable }
        guard runtime.guest.isConnected, runtime.netConnected, snapshot != nil else { return .starting }
        guard let session = readySession else { return .unavailable }
        guard admittedItems.contains(where: { $0.id == id }), let service = session.results[id], service.state != .starting else { return .starting }
        guard service.state == .running, service.instanceID != nil else { return .unavailable }
        return proxy.forwarding(id) ? .forwarding : .unavailable
    }

    /// Match the complete acknowledged install (including source and both
    /// digests), not just the service ID or the latest global sync generation.
    func providerAccess() -> ProviderAccess? {
        guard let runtime, let vm = runtime.readyVM, let peer, let session = readySession,
              let entry = eligible.first(where: { $0.id == "magpie" }), admittedItems.contains(entry),
              runtimeAvailability(entry) == .forwarding, let instance = session.results[entry.id]?.instanceID,
              let credential = credentials[entry.id], let revision = proxy.revision(for: credential) else { return nil }
        let network = runtime.netGeneration
        let key = ProviderAccess.Key(runtime: ObjectIdentifier(runtime), vm: vm,
                                     connection: runtime.guest.connectionGeneration, network: network,
                                     route: revision, instance: instance, supported: peer.supportsManagement)
        let console = peer.supportsConsole && consoleEntry == entry
        return ProviderAccess(key: key, console: console) { [proxy, gate] in
            gate.forwardingIsCurrent(network) && proxy.revision(for: credential) == revision
        }
    }

    func networkChanged(generation: Int?) {
        defer { runtime?.objectWillChange.send() }
        guard let generation else { proxy.setNetwork(nil); return }
        let proxy = self.proxy
        gate.publish(ifCurrent: generation) { proxy.setNetwork(generation) }
        if reconcileExhausted {
            resetReconcileBackoff()
            queueReconcile()
        }
    }

    func disconnected() {
        attachment = UUID()
        peer = nil
        snapshot = nil
        admittedItems = []
        resetReconcileBackoff()
        cancelUnsent()
        refreshForwarding()
        runtime?.objectWillChange.send()
    }

    func receivePing(_ body: GuestChannel.Body, scheduleReconcile: Bool = true) {
        guard let next = GuestPluginProtocol.Peer(body) else { disconnected(); return }
        if peer?.bootID != next.bootID { disconnected() }
        if generationBoot != next.bootID {
            generationBoot = next.bootID
            sent = 0
            probeDeadline = .now.advanced(by: probeWindow)
            resetReconcileBackoff()
        }
        // Even after a positive ping, keep the original boot's deadline across reconnects.
        // A reported host is usable immediately; only an absent host needs the probe window.
        if next.sweep == .unknown || next.sweep == .residual
            || probeDeadline.map({ .now >= $0 }) == true {
            probeDeadline = nil
        }
        peer = next
        sent = max(sent, next.generation)
        refreshForwarding()
        if scheduleReconcile { queueReconcile() }
    }

    func receive(_ event: GuestProtocol.Event) {
        if reconcileExhausted, case .pluginForward = event {
            resetReconcileBackoff()
            queueReconcile()
        } else if reconcileExhausted, case .pluginState = event {
            resetReconcileBackoff()
            queueReconcile()
        }
        guard let current = snapshot else { return }
        switch event {
        case .pluginForward(let boot, let ready) where boot == current.bootID:
            snapshot?.ready = ready
        case .pluginState(let boot, let generation, let status)
            where boot == current.bootID && generation >= current.generation:
            snapshot?.results[status.id] = status
        default: return
        }
        refreshForwarding()
        runtime?.objectWillChange.send()
    }

    private func cancelUnsent() {
        commands.invalidate()
        reconcileTask?.cancel()
        reconcileTask = nil
    }

    private func queueReconcile(after delay: Duration = .zero) {
        guard reconcileTask == nil, !reconcileExhausted, canStart, peer?.supportsSync == true,
              !eligible.isEmpty || sent > 0 || startupBanned else { return }
        let revision = commands.current
        reconcileTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, self.commands.current == revision else { return }
            let retry = await self.reconcile()
            guard self.commands.current == revision else { return }
            self.reconcileTask = nil
            if let retry { self.queueReconcile(after: retry) }
        }
    }

    private func reconcile() async -> Duration? {
        guard canStart, let runtime else { return nil }
        let revision = commands.current
        // The guest may finish probing while there are no enabled extensions to reconcile.
        if peer?.host != true, !startupBanned {
            let body = try? await runtime.guest.sendAsync(.ping, timeout: 1)
            if let body, commands.current == revision {
                receivePing(body)
            }
            guard commands.current == revision, canStart else { return nil }
            guard body != nil else { return nextReconcileBackoff() }
            if peer?.host != true, probeDeadline.map({ .now < $0 }) == true { return .milliseconds(200) }
        }
        do {
            let response = try await sync(stop: nil, empty: startupBanned, timeout: 10)
            if response.results.values.contains(where: { $0.code == "stop_timeout" }) {
                return nextReconcileBackoff()
            }
            resetReconcileBackoff()
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            guard commands.current == revision else { return nil }
            if let guestError = error as? GuestChannel.GuestError,
               guestError.code == "stale_generation" || guestError.code == "stale_instance" {
                snapshot = nil
                refreshForwarding()
                try? await reping(deadline: .now.advanced(by: .seconds(2)), scheduleReconcile: true)
            }
            return nextReconcileBackoff()
        }
    }

    private func sync(stop: String?, empty: Bool, timeout: TimeInterval) async throws -> GuestPluginProtocol.Snapshot {
        guard let runtime, runtime.vmState == .running, !runtime.pluginAdmissionClosed,
              let peer, runtime.guest.isConnected, sent < UInt64.max else { throw PluginControlError.busy }
        // Settings can have been repaired or become unreadable since the last queued reconciliation.
        if settings != AccountPluginSettings.read(runtime.id, in: runtime.paths) { refreshListeners() }
        let expected = empty || startupBanned || peer.host == false ? [] : eligible.filter {
            $0.id != stop && $0.id != runtime.pluginBeingEdited
        }
        let items = expected.map {
            GuestPluginProtocol.Item(id: $0.id, version: $0.version, sha256: $0.sha256,
                                     treeSHA256: $0.treeSHA256, entry: $0.entry, enabled: true,
                                     console: peer.supportsConsole && consoleEntry == $0 ? true : nil)
        }
        mayHaveStarted.formUnion(expected.map(\.id))
        sent += 1
        let command = GuestPluginProtocol.Sync(bootID: peer.bootID, generation: sent, items: items, stopIDs: stop.map { [$0] } ?? [])
        let connection = attachment
        let authorization = commands.current
        let commands = self.commands
        try Task.checkCancellation()
        let box = GuestChannel.PendingRequestBox()
        let guest = runtime.guest
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let id = guest.send(.pluginSync(command), timeout: timeout, admit: { commands.current == authorization }) { [weak self] result in
                    if case .failure(let error as CancellationError) = result {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let self, self.attachment == connection, self.peer?.bootID == peer.bootID else {
                        continuation.resume(throwing: PluginControlError.busy)
                        return
                    }
                    switch result {
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    case .success(let body):
                        guard let reply = command.response(body) else {
                            self.snapshot = nil
                            self.refreshForwarding()
                            continuation.resume(throwing: PluginControlError.busy)
                            return
                        }
                        if reply.generation > (self.snapshot?.generation ?? 0) {
                            self.snapshot = reply
                            self.admittedItems = expected
                            self.refreshForwarding()
                            self.runtime?.objectWillChange.send()
                        }
                        continuation.resume(returning: reply)
                    }
                }
                if let id, !box.attach(id) {
                    guest.cancelPending(id)
                }
            }
        } onCancel: {
            if let id = box.cancel() {
                Task { @MainActor [weak guest] in guest?.cancelPending(id) }
            }
        }
    }

    /// A failed guest keeps its desired item. Remove just that item and await the stop proof.
    /// Releasing the edit schedules reconciliation with the current, unchanged user intent.
    func retry(_ id: String) async throws {
        guard let runtime, let entry = eligible.first(where: { $0.id == id }),
              projection(entry).phase == .failed, snapshot?.results[id]?.state == .failed,
              snapshot?.results[id]?.code != "artifact_mismatch", !artifactFailures.contains(id),
              let owner = runtime.beginPluginEdit(id) else { throw PluginControlError.busy }
        defer { runtime.finishPluginEdit(owner) }
        try await proveStopped(id, owner: owner, timeout: PluginManager.disableTimeout(vm: runtime.vmState))
    }

    /// Cancelling the wait cannot recall a stop already delivered to the guest.
    /// Don't route to the pre-stop instance while permit release queues a fresh sync.
    func recoveryAfterCancelledStop(of entry: PluginLibrary.Entry, wasEnabled: Bool) -> (@MainActor () -> Bool)? {
        admittedItems.removeAll { $0.id == entry.id }
        // A previously started but disabled service still needs a stop proof, never a restart.
        guard wasEnabled else { return nil }
        let connection = attachment
        let generation = sent
        let original = settings
        let credential = credentials[entry.id]
        return { [self] in
            attachment == connection && (readySession?.generation ?? 0) > generation
                && admittedItems.contains(entry) && settings == original && credentials[entry.id] == credential
                && runtimeAvailability(entry) == .forwarding
        }
    }

    func proveStopped(_ plugin: String?, owner: AccountTxn.Permit, timeout: Duration) async throws {
        cancelUnsent()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while let runtime, runtime.ownsPluginStopPermit(owner), !runtime.pluginAdmissionClosed, .now < deadline {
            try Task.checkCancellation()
            if runtime.vmState == .stopped { return }
            if runtime.vmState == .running, runtime.guest.isConnected {
                if peer == nil { try await reping(deadline: deadline) }
                // With a device present, capability absence alone is insufficient after a
                // guestd restart. A VM which never received any enabled item cannot hold an
                // instance, even on a legacy guest that cannot prove a clean cgroup sweep.
                if owner.kind == .exportBackup, runtime.pluginDeviceAttached, supportsGuest == false, mayHaveStarted.isEmpty {
                    guard runtime.ownsPluginStopPermit(owner), !runtime.pluginAdmissionClosed else {
                        throw PluginControlError.busy
                    }
                    return
                }
                if peer != nil {
                    guard peer?.supportsSync == true else { throw PluginControlError.busy }
                    do {
                        let proof = try await sync(stop: plugin, empty: plugin == nil, timeout: seconds(until: deadline))
                        guard runtime.ownsPluginStopPermit(owner), !runtime.pluginAdmissionClosed, .now <= deadline,
                              proof.bootID == peer?.bootID else { throw PluginControlError.busy }
                        if plugin.map(proof.provesStopped) ?? proof.provesEmpty { return }
                        if proof.sweep == .residual || proof.sweep == .unknown
                            || proof.results.values.contains(where: { $0.code == "stop_timeout" }) {
                            throw PluginControlError.busy
                        }
                    } catch let error as GuestChannel.GuestError {
                        if error.code == "stale_generation" || error.code == "stale_instance" {
                            try await reping(deadline: deadline)
                        } else if error.code != nil && error.code != "busy" {
                            throw PluginControlError.busy
                        }
                    }
                }
            }
            try await ContinuousClock().sleep(until: min(deadline, .now.advanced(by: .milliseconds(150))))
        }
        if runtime?.ownsPluginStopPermit(owner) == true, runtime?.vmState == .stopped { return }
        throw PluginControlError.timeout
    }

    private func reping(deadline: ContinuousClock.Instant, scheduleReconcile: Bool = false) async throws {
        guard let runtime, .now < deadline else { return }
        let connection = attachment
        if let body = try? await runtime.guest.sendAsync(.ping, timeout: min(1, seconds(until: deadline))),
           attachment == connection, runtime.guest.isConnected {
            receivePing(body, scheduleReconcile: scheduleReconcile)
        }
    }

    private func seconds(until deadline: ContinuousClock.Instant) -> TimeInterval {
        let duration = ContinuousClock.now.duration(to: deadline).components
        return max(0.001, Double(duration.seconds) + Double(duration.attoseconds) / 1e18)
    }

    struct Projection: Equatable {
        let phase: PluginPhase
        let enabled: Bool
        let toggleAllowed: Bool
        let port: UInt16?
        let listening: Bool
        let failureCode: String?
    }

    func projection(_ entry: PluginLibrary.Entry) -> Projection {
        let intended: Bool
        if case .available(let config) = settings { intended = config.plugins[entry.id]?.enabled == true }
        else { intended = false }
        let phase: PluginPhase
        let enabled: Bool
        let toggleAllowed: Bool
        let status = snapshot?.results[entry.id]
        if entry.state == .removing {
            (phase, enabled, toggleAllowed) = (.removing, intended, false)
        } else if settings == .unreadable {
            (phase, enabled, toggleAllowed) = (.settingsUnreadable, false, false)
        } else if let runtime, runtime.mode == .fixedNode, runtime.config.proxy?.isPendingBinding != true {
            enabled = intended
            if startupBanned { (phase, toggleAllowed) = (.paused, false) }
            else if runtime.operation != nil || runtime.pluginBeingEdited == entry.id
                || runtime.vmState == .stopping || runtime.pluginAdmissionClosed {
                (phase, toggleAllowed) = (lastPhase[entry.id] ?? (intended ? .waitingVM : .stopped), false)
            } else if !intended { (phase, toggleAllowed) = (.stopped, true) }
            else if runtime.vmState == .stopped { (phase, toggleAllowed) = (.waitingVM, true) }
            else if runtime.vmState == .starting { (phase, toggleAllowed) = (.starting, true) }
            else if !runtime.pluginDeviceAttached {
                (phase, toggleAllowed) = (runtime.pluginStoreUnavailable ? .storeUnavailable : .restartRequired, true)
            } else if peer == nil || supportsGuest == nil { (phase, toggleAllowed) = (.starting, true) }
            else if supportsGuest == false { (phase, toggleAllowed) = (.unsupported, false) }
            else if snapshot == nil { (phase, toggleAllowed) = (reconcileExhausted ? .unavailable : .starting, true) }
            else if !runtime.netConnected {
                (phase, toggleAllowed) = (runtime.pluginNetworkPaused ? .paused : .starting, true)
            } else if portFailures.contains(entry.id) { (phase, toggleAllowed) = (.portInUse, true) }
            else if status?.state == .failed || credentials[entry.id] == nil || artifactFailures.contains(entry.id) {
                (phase, toggleAllowed) = (.failed, true)
            } else if snapshot?.ready != true { (phase, toggleAllowed) = (.unavailable, true) }
            else if proxy.forwarding(entry.id) { (phase, toggleAllowed) = (.running, true) }
            else { (phase, toggleAllowed) = (.starting, true) }
        } else {
            (phase, enabled, toggleAllowed) = (.notAllowed, false, false)
        }
        lastPhase[entry.id] = phase
        return Projection(phase: phase, enabled: enabled, toggleAllowed: toggleAllowed, port: credentials[entry.id]?.hostPort,
                          listening: proxy.listening(entry.id),
                          failureCode: artifactFailures.contains(entry.id) ? "artifact_mismatch"
                              : (credentials[entry.id] == nil ? "missing_credential" : status?.code))
    }

    func copyToken(for entry: PluginLibrary.Entry, to pasteboard: NSPasteboard = .general) -> Bool {
        guard projection(entry).phase == .running, let token = credentials[entry.id]?.token else { return false }
        return BackupPassphraseClipboard.copy(token, to: pasteboard, marker: BackupPassphraseClipboard.pluginMarker)
    }
}

/// Invalidates control frames that are queued behind an earlier write on vsock 1024.
private final class PluginCommandGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0

    var current: UInt64 { lock.withLock { generation } }
    func invalidate() { lock.withLock { generation &+= 1 } }
}

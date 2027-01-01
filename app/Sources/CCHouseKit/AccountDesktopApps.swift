import CCHCore
import Foundation

@MainActor
final class AccountDesktopApps {
    private weak var runtime: AccountRuntime?
    private var catalog: DesktopAppCatalog? { runtime?.store.desktopCatalog }

    private struct Binding {
        let vm: UUID
        let disk: DesktopDiskIdentity?
        let registration: DesktopAppRegistration?
        let share: DesktopArtifactStore.ShareRoot?
        let metadata: DesktopAppMetadataShare?
        let cpus: Int
        let memoryMiB: UInt64
    }

    private struct Peer {
        let boot: String
        let build: String?
        let capabilities: Set<String>
    }

    private struct Freeze {
        let permit: AccountTxn.Permit
        let vm: UUID
        let connection: UUID
        let boot: String
        let context: DesktopGuest.Context?
        let lease: String?
        let clear: Bool
    }

    /// The socket write queue checks the ticket again immediately before writing.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var token = UUID()
        func invalidate() { lock.withLock { token = UUID() } }
        func ticket() -> @Sendable () -> Bool {
            let expected = lock.withLock { token }
            return { self.lock.withLock { self.token == expected } }
        }
    }

    private let gate = Gate()
    private var binding: Binding?
    private var peer: Peer?
    private var context: DesktopGuest.Context?
    private var sessionEvents: Set<DesktopGuest.EventName> = []
    private var connection = UUID()
    private var state: DesktopGuest.State?
    private var focus: DesktopGuest.Focus = .none
    private var job: DesktopGuest.Job?
    private var policy: UInt64 = 0
    private var acknowledgedPolicy: UInt64?
    private var policyRevision = UUID()
    private var helloTask: Task<Void, Never>?
    private let helloGate = Gate()
    private var pendingHello: DesktopGuest.Context?
    private var needsRedial = false
    private(set) var attempts = 0
    private var deferredReconcile = false
    private(set) var handshakeFailed = false {
        didSet { if oldValue != handshakeFailed { runtime?.objectWillChange.send() } }
    }
    private var updateTask: Task<Void, Never>?
    private var revocationTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var recoveringInstall: DesktopAppRegistration.Pending?
    private var completedInstall: DesktopAppRegistration.Pending?
    private var readinessPing: UInt64?
    private var backup: Freeze?
    private var backupLeaseID: String?
    private var packageLease: (id: String, artifact: DesktopArtifactStore.BundleLease?)?
    private var expectedPackage: (jobID: String, authorization: DesktopGuest.Authorization)?
    private var packageRevoked = false
    private var knownActiveVersion: String?
    private var knownInstance: String?
    private var focusRequest: (id: String, current: @Sendable () -> Bool)?
    private var cachedGrant: DesktopAppRegistration.Grant?
    private var cachedInspection: DesktopAppRegistration.Inspection?
    #if DEBUG
    var registrationInspectorForTesting: ((URL, URL, URL?) -> DesktopAppRegistration.Inspection)?
    #endif
    /// The same runtime can outlive both the VM and the instance targeted by Exit.
    var onExitInvalidated: ((_ stillUnverified: Bool) -> Void)?
    var onFocus: ((DesktopGuest.Focus) -> Void)?
    var onOAuth: ((DesktopGuest.OAuthStage) -> Void)?
    var guestSpaceExec: (@MainActor (AccountRuntime, [String], TimeInterval) async throws -> Int32)?

    init(runtime: AccountRuntime) { self.runtime = runtime }

    struct Presentation: Equatable {
        var installed: DesktopAppRegistration.Installed?
        var pending: DesktopGuest.Kind?
        var diskMismatch = false
        var grant: DesktopAppRegistration.Grant?
        var recordUnreadable = false
        var knownActiveVersion: String?
        var canExit = false
        var hasControl = false
        var legacy = false
    }

    var hasControl: Bool {
        guard let runtime else { return false }
        return runtime.allowsDesktopControl && context != nil && binding?.vm == runtime.readyVM && runtime.guest.isConnected
    }

    var legacy: Bool {
        guard let runtime, runtime.guest.isConnected else { return false }
        return peer?.capabilities.contains(DesktopGuest.controlCapability) == false ||
            runtime.guestBuild.map { Self.knownLegacyGuestBuilds.contains($0) } == true
    }

    /// The persisted record is bound to the current disk, including while the VM is off.
    /// Losing the control socket does not prove that the previous instance stopped.
    /// Uses a cached `DesktopAppRegistration.Inspection` refreshed on VM lifecycle transitions,
    /// package writes, disk resets, and explicit refreshes so repeated renders / 0.5 s ticks stay off disk.
    var presentation: Presentation {
        var result = Presentation(knownActiveVersion: knownActiveVersion)
        guard runtime != nil else { return result }
        result.hasControl = hasControl
        result.canExit = result.hasControl && knownInstance != nil
        result.legacy = legacy
        switch currentInspection() {
        case .absent:
            break
        case .matched(let record):
            result.pending = record.pending?.kind
            if state?.entry?.install != .absent { result.installed = record.apps.first }
        case .diskMismatch:
            result.diskMismatch = true
            if runtime?.restorePending == false { result.grant = cachedGrant }
        case .unreadable:
            result.recordUnreadable = true
        }
        return result
    }

    private func inspectRegistration(in directory: URL, disk: URL, root: URL) -> DesktopAppRegistration.Inspection {
        #if DEBUG
        if let override = registrationInspectorForTesting {
            return override(directory, disk, root)
        }
        #endif
        let inspected = DesktopAppRegistration.inspect(in: directory, disk: disk, root: root)
        cachedGrant = nil
        if case .diskMismatch = inspected, let current = try? DesktopDiskIdentity(disk: disk) {
            cachedGrant = .init(inspected, current: current)
        }
        return inspected
    }

    private func currentInspection() -> DesktopAppRegistration.Inspection {
        if let cachedInspection { return cachedInspection }
        guard let runtime else { return .absent }
        let inspected = inspectRegistration(in: runtime.paths.accountDir(runtime.id),
                                            disk: runtime.paths.disk(runtime.id),
                                            root: runtime.paths.root)
        cachedInspection = inspected
        return inspected
    }

    func refreshRegistration(notify: Bool = true) {
        guard let runtime else {
            cachedInspection = nil
            return
        }
        let previous = cachedInspection
        let oldGrant = cachedGrant
        let fresh = inspectRegistration(in: runtime.paths.accountDir(runtime.id),
                                        disk: runtime.paths.disk(runtime.id),
                                        root: runtime.paths.root)
        cachedInspection = fresh
        if notify, previous != fresh || oldGrant != cachedGrant {
            runtime.objectWillChange.send()
        }
    }

    private func recordWrittenRegistration(_ record: DesktopAppRegistration) {
        let previous = cachedInspection
        cachedInspection = .matched(record)
        if previous != cachedInspection {
            runtime?.objectWillChange.send()
        }
    }

    func beginVM(_ vm: UUID, disk: DesktopDiskIdentity?, registration: DesktopAppRegistration?,
                 share: DesktopArtifactStore.ShareRoot?, metadata: DesktopAppMetadataShare?,
                 cpus: Int = VMResourcePlan.desktopCPUs, memoryMiB: UInt64) {
        disconnected()
        binding = Binding(vm: vm, disk: disk, registration: registration, share: share,
                          metadata: metadata, cpus: cpus, memoryMiB: memoryMiB)
        refreshRegistration(notify: true)
        publish()
    }

    func endVM() {
        binding = nil
        attempts = 0
        handshakeFailed = false
        backup = nil
        backupLeaseID = nil
        packageLease = nil
        expectedPackage = nil
        packageRevoked = false
        knownActiveVersion = nil
        knownInstance = nil
        onExitInvalidated?(false)
        revocationTask?.cancel()
        revocationTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        recoveringInstall = nil
        completedInstall = nil
        refreshRegistration(notify: true)
        disconnected()
    }

    func disconnected() {
        gate.invalidate()
        if knownInstance != nil { onExitInvalidated?(true) }
        connection = UUID()
        context = nil
        peer = nil
        sessionEvents = []
        readinessPing = nil
        policy = 0
        acknowledgedPolicy = nil
        state = nil
        focus = .none
        focusRequest = nil
        pendingHello = nil
        needsRedial = false
        deferredReconcile = false
        helloGate.invalidate()
        helloTask?.cancel()
        helloTask = nil
        updateTask?.cancel()
        updateTask = nil
        publish()
    }

    func receivePing(_ ping: GuestChannel.Body, vm: UUID) {
        guard binding?.vm == vm, runtime?.readyVM == vm, runtime?.allowsDesktopControl == true,
              runtime?.guest.isConnected == true, let boot = ping["guestd_boot_id"]?.string,
              DesktopGuest.validID(boot) else { return }
        let capabilities = Set(ping["capabilities"]?.strings ?? [])
        let changed = peer?.capabilities != capabilities
        if let peer, peer.boot != boot || (peer.capabilities.contains(DesktopGuest.controlCapability) &&
                                          !capabilities.contains(DesktopGuest.controlCapability)) {
            // A changed ping cannot prove this transport has never accepted Hello.
            disconnected()
            needsRedial = true
        }
        let peer = Peer(boot: boot, build: ping["build"]?.string, capabilities: capabilities)
        self.peer = peer
        guard capabilities.contains(DesktopGuest.controlCapability), !legacy, context == nil, helloTask == nil,
              !handshakeFailed else {
            if changed { permissionChanged() } else { publish() }
            return
        }
        startHandshake(peer, vm: vm)
    }

    func retryHandshake() {
        guard handshakeFailed, let runtime, runtime.allowsDesktopControl, runtime.guest.isConnected,
              let vm = binding?.vm, vm == runtime.readyVM, let peer,
              peer.capabilities.contains(DesktopGuest.controlCapability), helloTask == nil,
              runtime.lifecycleRefusal == nil else { return }
        attempts = 0
        handshakeFailed = false
        startHandshake(peer, vm: vm)
    }

    private func startHandshake(_ peer: Peer, vm: UUID) {
        let epoch = connection
        helloTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.connection == epoch { self.helloTask = nil } }
            await self.handshake(peer, vm: vm, epoch: epoch)
        }
    }

    /// Attempts belong to the VM, including across redials. Only a completed snapshot
    /// publishes the context to commands, policy sync and event handlers.
    private func handshake(_ peer: Peer, vm: UUID, epoch: UUID) async {
        guard let runtime else { return }
        let channel = runtime.guest
        let ticket = helloGate.ticket()
        func current() -> Bool {
            helloTask?.isCancelled == false && binding?.vm == vm && runtime.readyVM == vm && runtime.allowsDesktopControl &&
                channel.isConnected && connection == epoch && self.peer?.boot == peer.boot
        }
        func backOff() async {
            if attempts < 3 {
                try? await Task.sleep(for: attempts == 1 ? .milliseconds(500) : .seconds(2))
            }
        }
        while current(), attempts < 3 {
            if needsRedial {
                guard runtime.allowsDesktopRedial, backupLeaseID == nil, packageLease == nil else { break }
                let proxy = runtime.plugins.proxy
                if channel.hasPendingRequests {
                    // Spend an existing attempt waiting for unrelated RPCs to finish.
                    guard !proxy.hasAdmittedClients else { break }
                    attempts += 1
                    await backOff()
                    continue
                }
                guard channel.reconnect(ifAdmitted: proxy.withdrawGuestsIfIdle) else { break }
                return
            }
            attempts += 1
            do {
                if pendingHello == nil {
                    let events = DesktopGuest.EventName.allCases.filter {
                        $0 != .oauth || peer.capabilities.contains(DesktopGuest.oauthCapability)
                    }
                    let frame = DesktopGuest.Request.hello(boot: peer.boot, client: DesktopGuest.newID(), events: events)
                    let reply = try await channel.desktop(frame, timeout: 3, admit: ticket)
                    guard current(), case .hello(let accepted) = reply.payload else { return }
                    pendingHello = reply.context
                    sessionEvents = Set(accepted)
                }
                guard let pendingHello else { return }
                // Commit the validated snapshot in wire order. A state event on the next
                // line can already describe a different session before this task resumes.
                _ = try await channel.desktop(.command(pendingHello, .status()), timeout: 3, admit: ticket) { [self] reply in
                    guard current(), ticket() else { return }
                    guard case .status(let snapshot) = reply.payload, snapshot.state.policy <= policy,
                          !stopsOtherInstance(snapshot.state) else {
                        throw DesktopGuest.Code.staleGeneration
                    }
                    self.pendingHello = nil
                    context = reply.context
                    attempts = 0
                    apply(snapshot)
                    catalogChanged()
                    reconcileAfterReconnect()
                }
                return
            } catch {
                guard current() else { return }
                // Only a frame cancelled before the writer commits is safe to resend.
                // After an acknowledged Hello, retry the read using its original client.
                let failure = error as? GuestChannel.DesktopRequestFailure
                needsRedial = pendingHello == nil ? failure != .notSent :
                    failure == .rejected(.staleGeneration) || error as? DesktopGuest.Code == .staleGeneration
                await backOff()
            }
        }
        if current() { handshakeFailed = true }
    }

    func receive(_ event: DesktopGuest.Event) {
        guard let context, binding?.vm == runtime?.readyVM,
              event.isCurrent(for: context, events: sessionEvents) else { return }
        switch event.payload {
        case .state(let state):
            guard state.policy >= (acknowledgedPolicy ?? 0), state.policy <= policy, !stopsOtherInstance(state) else { return }
            if event.context != context {
                self.context = event.context
                focus = .none
                focusRequest = nil
                gate.invalidate()
                permissionChanged()
            }
            updateState(state)
            if state.device == .ready, state.session == .ready, state.resource == .ready,
               peer?.capabilities.contains(DesktopGuest.appsCapability) == false,
               readinessPing != event.context.generation, let runtime, let vm = binding?.vm {
                readinessPing = event.context.generation
                let epoch = connection
                runtime.guest.send(.ping, timeout: 3) { [weak self] result in
                    guard let self, self.connection == epoch, case .success(let ping) = result else { return }
                    self.receivePing(ping, vm: vm)
                }
            }
        case .focus(let focus, let id):
            if let id {
                guard focusRequest?.id == id, focusRequest?.current() == true else { return }
            }
            if case .app(let instance) = focus, instance != state?.entry?.instance { return }
            self.focus = focus
            publish()
            if id == nil { onFocus?(focus) }
            return
        case .job(let job):
            guard job.id == self.job?.id || job.id == expectedPackage?.jobID else { return }
            self.job = job
        case .quiesced:
            // A lease must be queried immediately before crossing an export/package boundary.
            break
        case .oauth(let instance, let stage):
            guard runtime?.operation == nil, backupLeaseID == nil, packageLease == nil,
                  state?.entry?.instance == instance, admission == .available else { return }
            onOAuth?(stage)
        }
        publish()
    }

    private func stopsOtherInstance(_ state: DesktopGuest.State) -> Bool {
        guard let knownInstance, let entry = state.entry, entry.run == .stopped,
              let instance = entry.instance else { return false }
        return knownInstance != instance
    }

    private func updateState(_ state: DesktopGuest.State, job: DesktopGuest.Job? = nil) {
        let wasReady = self.state?.device == .ready && self.state?.session == .ready && self.state?.resource == .ready
        let previousVersion = self.state?.entry?.version
        let previousInstance = knownInstance
        self.state = state
        if state.entry?.run == .stopped || state.entry?.install == .absent {
            knownActiveVersion = nil
            knownInstance = nil
        } else if let entry = state.entry, let version = entry.version, let instance = entry.instance {
            knownActiveVersion = version
            knownInstance = instance
        }
        if previousInstance != knownInstance { onExitInvalidated?(false) }
        if case .app(let instance) = focus, instance != state.entry?.instance { focus = .none }
        let ready = state.device == .ready && state.session == .ready && state.resource == .ready
        if wasReady != ready || (previousVersion != state.entry?.version && !isStagingUpgrade(state, job: job)) {
            permissionChanged()
        }
        stopRevokedInstance()
    }

    // While staging, guestd reports incomplete without a version. Reissuing policy
    // for that transition alone would withdraw the very permission the job needs.
    private func isStagingUpgrade(_ state: DesktopGuest.State, job: DesktopGuest.Job?) -> Bool {
        guard state.entry?.install == .incomplete, canUseNetwork, !packageRevoked,
              let id = expectedPackage?.jobID, packageLease?.id == id,
              let pending = try? registration().pending, pending.kind == .upgrade, pending.jobID == id
        else { return false }
        // Unsolicited state events carry no job. Check the job on status replies too.
        guard let job else { return true }
        return job.id == id && job.kind == .upgrade && (job.state == .accepted || job.state == .running)
    }

    private var canUseNetwork: Bool { runtime?.desktopNetworkReady == true }

    private var deviceAdmission: DesktopAppProjection.Admission {
        deviceAdmission(requireNetwork: true)
    }

    private func deviceAdmission(requireNetwork: Bool) -> DesktopAppProjection.Admission {
        guard let runtime, let binding, binding.vm == runtime.readyVM else { return .unavailable }
        guard binding.memoryMiB >= UInt64(VMResourcePlan.desktopMemoryMiB),
              binding.cpus >= VMResourcePlan.desktopCPUs else { return .memoryRequired }
        guard !requireNetwork || canUseNetwork else { return .offline }
        guard let share = binding.share, share.isStillInPlace(in: runtime.paths),
              binding.metadata?.isStillInPlace() == true else { return .restartRequired }
        guard let context, context.generation > 0, peer?.capabilities.contains(DesktopGuest.appsCapability) == true,
              state?.device == .ready, state?.session == .ready, state?.resource == .ready,
              binding.registration != nil else { return .unavailable }
        return .available
    }

    private var admission: DesktopAppProjection.Admission {
        admission(requireNetwork: true)
    }

    private func admission(requireNetwork: Bool) -> DesktopAppProjection.Admission {
        let hardware = deviceAdmission(requireNetwork: requireNetwork)
        guard hardware == .available else { return hardware }
        guard let runtime, let revocations = catalog?.revocations, catalog?.library != nil else { return .unavailable }
        if catalog?.library?.entries.first?.state == .removing || backupLeaseID != nil ||
            packageLease != nil || runtime.operation != nil { return .busy }
        if let version = state?.entry?.version, revocations.contains(where: {
            $0.matches(id: DesktopGuest.appID, version: version)
        }) { return .revoked }
        return .available
    }

    private func publish() {
        guard let runtime else { return }
        let projection = DesktopAppProjection(admission: admission, installed: state?.entry, guest: state, focus: focus, job: job,
                                              fetching: catalog?.refreshing == true,
                                              removing: catalog?.library?.entries.first?.state == .removing)
        if runtime.desktopAppProjection != projection { runtime.desktopAppProjection = projection }
    }

    func permissionChanged() {
        if runtime?.allowsDesktopControl != true {
            helloGate.invalidate()
            helloTask?.cancel()
        }
        policyRevision = UUID()
        gate.invalidate()
        publish()
        guard context != nil, updateTask == nil else { return }
        let epoch = connection
        updateTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.connection == epoch { self.updateTask = nil } }
            // An in-flight package owns its install policy. Any policy change invalidates its
            // queued send, and may turn off installation while dpkg settles.
            while self.connection == epoch, !Task.isCancelled {
                let revision = self.policyRevision
                do { try await self.syncPolicy() }
                catch {
                    if self.policyRevision == revision { self.closeUnverifiedPolicy(epoch: epoch); return }
                }
                if self.policyRevision == revision { return }
            }
        }
    }

    func catalogChanged() {
        if let target = expectedPackage?.authorization.appVersion,
           catalog?.revocations?.contains(where: { $0.matches(id: DesktopGuest.appID, version: target) }) != false {
            packageRevoked = true
        }
        permissionChanged()
        stopRevokedInstance()
    }

    private func stopRevokedInstance() {
        guard let version = knownActiveVersion, let instance = knownInstance,
              catalog?.lastVerifiedRevocations.contains(where: { $0.matches(id: DesktopGuest.appID, version: version) }) == true,
              revocationTask == nil else { return }
        let vm = binding?.vm
        revocationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.binding?.vm == vm {
                    self.revocationTask = nil
                    if self.knownInstance != instance { self.stopRevokedInstance() }
                }
            }
            do {
                await self.updateTask?.value
                guard self.binding?.vm == vm, !Task.isCancelled else { return }
                try await self.stopInstance(instance)
            }
            catch {
                guard self.binding?.vm == vm, self.knownInstance == instance, let runtime = self.runtime else { return }
                _ = runtime.stop(force: true)
            }
        }
    }

    private func closeUnverifiedPolicy(epoch: UUID) {
        guard connection == epoch else { return }
        acknowledgedPolicy = nil
        gate.invalidate()
        runtime?.guest.reconnect()
    }

    private func status(_ query: DesktopGuest.StatusQuery?, timeout: TimeInterval = 10) async throws -> DesktopGuest.Status {
        let instance = knownInstance
        let reply = try await send(.status(query), timeout: timeout)
        // A newer instance event may already have run while the reply was queued.
        guard instance == knownInstance, case .status(let status) = reply.payload,
              status.state.policy <= policy, !stopsOtherInstance(status.state) else {
            throw DesktopGuest.Code.staleGeneration
        }
        if context != reply.context {
            context = reply.context
            gate.invalidate()
        }
        apply(status)
        return status
    }

    private func apply(_ status: DesktopGuest.Status) {
        updateState(status.state, job: status.job)
        focus = status.focus
        if let observed = status.job { job = observed }
        publish()
    }

    private func send(_ command: DesktopGuest.Command, timeout: TimeInterval = 10,
                      admit: (@Sendable () -> Bool)? = nil) async throws -> DesktopGuest.Reply {
        guard let runtime, let context, let binding, runtime.readyVM == binding.vm, runtime.guest.isConnected
        else {
            if case .package = command { throw GuestChannel.DesktopRequestFailure.notSent }
            throw DesktopGuest.Code.unsupported
        }
        let epoch = connection
        let reply: DesktopGuest.Reply
        do {
            reply = try await runtime.guest.desktop(.command(context, command), timeout: timeout, admit: admit)
        } catch let failure as GuestChannel.DesktopRequestFailure {
            if case .rejected = failure {
                guard epoch == connection, binding.vm == self.binding?.vm, binding.vm == runtime.readyVM,
                      self.context == context else { throw DesktopGuest.Code.staleGeneration }
            }
            switch (command, failure) {
            case (.package, _), (.status(.job), _): throw failure
            case (_, .rejected(let code)): throw code
            case (_, .notSent): throw DesktopGuest.Code.stopUnverified
            }
        } catch let error as GuestChannel.GuestError {
            if let code = error.code.flatMap(DesktopGuest.Code.init(rawValue:)) { throw code }
            throw DesktopGuest.Code.stopUnverified
        }
        guard epoch == connection, binding.vm == self.binding?.vm, binding.vm == runtime.readyVM,
              runtime.guest.isConnected, self.context == context else { throw DesktopGuest.Code.staleGeneration }
        return reply
    }

    private func registration(allowHistorical: Bool = false) throws -> DesktopAppRegistration {
        guard let runtime, let binding, let disk = binding.disk,
              try DesktopDiskIdentity(disk: runtime.paths.disk(runtime.id)) == disk
        else { throw DesktopAppError.corruptState }
        let directory = runtime.paths.accountDir(runtime.id)
        let record = try DesktopAppRegistration.read(in: directory, root: runtime.paths.root)
        if let record, record.disk == disk {
            if let bound = binding.registration {
                guard bound.matches(record) else { throw DesktopAppError.corruptState }
            } else if !allowHistorical {
                throw DesktopAppError.corruptState
            }
            return record
        }
        guard allowHistorical, record == nil else {
            throw DesktopAppError.corruptState
        }
        return DesktopAppRegistration(disk: disk, neverAdmitted: false)
    }

    private func syncPolicy(launchOwner: AccountTxn.Permit? = nil,
                            installOwner: AccountTxn.Permit? = nil) async throws {
        guard let runtime, context != nil else { throw DesktopGuest.Code.unsupported }
        let revocations = catalog?.revocations
        let catalogAvailable = catalog?.library.map { $0.entries.first?.state != .removing } == true && revocations != nil
        let hardwareReady = deviceAdmission == .available
        let publicLaunch: Bool
        if hasControl, hardwareReady, catalogAvailable, runtime.operation == launchOwner, backupLeaseID == nil,
           packageLease == nil, let record = try? registration(), record.pending == nil, !record.neverAdmitted,
           let installed = record.apps.first, state?.entry?.install == .installed,
           state?.entry?.version == installed.version, state?.entry?.manifest == installed.digest,
           revocations?.contains(where: { $0.matches(id: DesktopGuest.appID, version: installed.version) }) == false {
            publicLaunch = true
        } else {
            publicLaunch = false
        }
        if launchOwner != nil, !publicLaunch { throw DesktopGuest.Code.notAllowed }
        let install = installOwner != nil && runtime.operation == installOwner && canUseNetwork &&
            hardwareReady && backupLeaseID == nil && !packageRevoked && catalogAvailable
        guard policy < DesktopAppRules.maxInteger else { throw DesktopGuest.Code.staleGeneration }
        policy += 1
        let generation = policy
        let epoch = connection
        let revision = policyRevision
        do {
            let reply = try await send(.policy(generation: generation, allowLaunch: publicLaunch, allowInstall: install,
                                               revoked: revocations ?? catalog?.lastVerifiedRevocations ?? []),
                                       timeout: 3, admit: publicLaunch || install ? launchTicket() : nil)
            guard reply.payload == .policy(generation), policy == generation, policyRevision == revision
            else { throw DesktopGuest.Code.staleGeneration }
            acknowledgedPolicy = generation
        } catch {
            if connection == epoch, policyRevision == revision { closeUnverifiedPolicy(epoch: epoch) }
            throw error
        }
    }

    private func launchTicket() -> @Sendable () -> Bool {
        let permission = gate.ticket()
        let network = runtime?.desktopNetworkTicket()
        return { permission() && network?() == true }
    }

    private func refreshCapabilities(_ runtime: AccountRuntime, vm: UUID) async throws {
        guard peer?.capabilities.contains(DesktopGuest.appsCapability) == false else { return }
        let epoch = connection
        let ping = try await runtime.guest.sendAsync(.ping, timeout: 3)
        guard binding?.vm == vm, epoch == connection else { throw DesktopGuest.Code.staleGeneration }
        receivePing(ping, vm: vm)
    }

    func open() async throws {
        guard let runtime, let catalog, let vm = binding?.vm, runtime.operation == nil else { throw DesktopAppError.busy }
        await catalog.refreshBeforeOpen(forDiskID: runtime.config.desktopDiskID)
        try Task.checkCancellation()
        guard vm == binding?.vm, runtime.operation == nil else { throw DesktopAppError.busy }
        try await refreshCapabilities(runtime, vm: vm)
        let observed = try await status(nil)
        guard observed.state.entry?.install == .installed, admission == .available,
              let permit = runtime.beginOperation(.desktopApps) else { throw DesktopGuest.Code.notAllowed }
        defer { runtime.finishOperation(permit) }
        await updateTask?.value
        try Task.checkCancellation()
        let record = try registration()
        guard record.pending == nil, record.apps.first?.version == observed.state.entry?.version,
              record.apps.first?.digest == observed.state.entry?.manifest else { throw DesktopAppError.corruptState }
        try await syncPolicy(launchOwner: permit)
        guard hasControl, let policy = acknowledgedPolicy, runtime.operation == permit,
              try registration() == record,
              canUseNetwork, catalog.library?.entries.first?.state != .removing,
              catalog.revocations?.contains(where: { $0.matches(id: DesktopGuest.appID, version: record.apps[0].version) }) == false
        else { throw DesktopGuest.Code.notAllowed }
        _ = try await send(.launch(policy: policy), admit: launchTicket())
    }

    struct ExitTarget: Equatable {
        let vm: UUID
        let connection: UUID
        let context: DesktopGuest.Context
        let instance: String
    }

    var exitTarget: ExitTarget? {
        guard hasControl, let vm = binding?.vm, let context, let instance = knownInstance else { return nil }
        return ExitTarget(vm: vm, connection: connection, context: context, instance: instance)
    }

    func exit(_ target: ExitTarget) async throws {
        guard exitTarget == target else { throw DesktopGuest.Code.stopUnverified }
        let current = try await status(nil)
        if knownInstance == nil { return }
        guard exitTarget == target, current.state.entry?.instance == target.instance else {
            throw DesktopGuest.Code.stopUnverified
        }
        try await stopInstance(target.instance)
    }

    private func stopInstance(_ instance: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        guard let target = exitTarget, target.instance == instance else { throw DesktopGuest.Code.stopUnverified }
        _ = try await send(.exit(instance: instance), timeout: 3)
        while let remaining = Self.remaining(until: deadline) {
            if knownInstance == nil { return }
            guard exitTarget == target else { throw DesktopGuest.Code.stopUnverified }
            _ = try await status(nil, timeout: min(remaining, 2))
            if knownInstance == nil { return }
            let nextCheck = ContinuousClock.now.advanced(by: .milliseconds(150))
            try await Task.sleep(until: min(deadline, nextCheck), clock: .continuous)
        }
        throw DesktopGuest.Code.stopUnverified
    }

    func activateApp() async throws {
        guard let catalog, let vm = binding?.vm else { throw DesktopGuest.Code.notAllowed }
        await catalog.refreshBeforeOpen(forDiskID: runtime?.config.desktopDiskID)
        guard binding?.vm == vm else { throw DesktopGuest.Code.staleGeneration }
        _ = try await status(nil)
        try await focusApp(requireNetworkTicket: true)
    }

    /// The latest guest-confirmed focus target (`applyFocus` and `receive(.focus)`).
    var confirmedFocus: DesktopGuest.Focus { focus }

    /// A workspace switch focuses an existing window using the current policy.
    /// Only an explicit Open should check the signed index over the network.
    func activateBrowser(timeout: TimeInterval = 10,
                         while current: @escaping @Sendable () -> Bool = { true }) async throws {
        let ticket = gate.ticket()
        guard current(), backupLeaseID == nil else { throw DesktopAppError.busy }
        try await applyFocus(.browser, timeout: timeout, while: { current() && ticket() })
    }

    func focusApp(timeout: TimeInterval = 10,
                  while current: @escaping @Sendable () -> Bool = { true }) async throws {
        try await focusApp(timeout: timeout, requireNetworkTicket: false, while: current)
    }

    private func focusApp(timeout: TimeInterval = 10,
                          requireNetworkTicket: Bool,
                          while current: @escaping @Sendable () -> Bool = { true }) async throws {
        await updateTask?.value
        guard current(), let entry = state?.entry, entry.hasWindow else { throw DesktopGuest.Code.noWindow }
        guard let instance = entry.instance, admission(requireNetwork: requireNetworkTicket) == .available,
              let acknowledgedPolicy, acknowledgedPolicy == policy else { throw DesktopGuest.Code.notAllowed }
        let record = try registration()
        guard record.pending == nil, !record.neverAdmitted, let installed = record.apps.first,
              installed.version == entry.version, installed.digest == entry.manifest
        else { throw DesktopAppError.corruptState }
        let ticket = requireNetworkTicket ? launchTicket() : gate.ticket()
        try await applyFocus(.app(instance: instance, policy: acknowledgedPolicy),
                             timeout: timeout, while: { current() && ticket() })
    }

    private func applyFocus(_ target: DesktopGuest.Activation, timeout: TimeInterval,
                            while current: @escaping @Sendable () -> Bool) async throws {
        let id = DesktopGuest.newID()
        focusRequest = (id, current)
        defer { if focusRequest?.id == id { focusRequest = nil } }
        let reply = try await send(.activate(focus: id, target), timeout: timeout, admit: current)
        guard focusRequest?.id == id, current(), case .focus(let echoedID, let confirmed) = reply.payload,
              echoedID == id else { throw DesktopGuest.Code.staleGeneration }
        if case .app(let instance) = confirmed, instance != state?.entry?.instance {
            throw DesktopGuest.Code.staleInstance
        }
        focus = confirmed
        publish()
    }

    // MARK: Online backup

    func freezeForBackup(_ permit: AccountTxn.Permit) async throws {
        guard let runtime, runtime.operation == permit, permit.kind == .exportBackup, let binding,
              let peer, runtime.guest.isConnected else { throw DesktopAppError.stopUnverified }
        let epoch = connection
        let token = DesktopGuest.newID()
        gate.invalidate()
        // The guest closes deep-link and launch admission on every result of quiesce.
        if peer.capabilities.contains(DesktopGuest.controlCapability) {
            if context == nil {
                await helloTask?.value
                try Task.checkCancellation()
            }
            guard let runtime = self.runtime, runtime.operation == permit, permit.kind == .exportBackup,
                  let binding = self.binding, runtime.readyVM == binding.vm,
                  let peer = self.peer, peer.capabilities.contains(DesktopGuest.controlCapability),
                  runtime.guest.isConnected, context != nil
            else { throw DesktopAppError.stopUnverified }
            let epoch = connection
            gate.invalidate()
            try await reconcilePending(owner: permit)
            guard self.binding?.vm == binding.vm, runtime.readyVM == binding.vm,
                  runtime.operation == permit, runtime.guest.isConnected,
                  connection == epoch, context != nil
            else { throw DesktopAppError.stopUnverified }
            try Task.checkCancellation()
            backupLeaseID = token
            let reply = try await send(.quiesce(lease: token, .backup), timeout: 10.5)
            guard case .quiescence(let result) = reply.payload,
                  connection == epoch, runtime.operation == permit
            else { throw DesktopAppError.stopUnverified }
            backup = Freeze(permit: permit, vm: binding.vm, connection: epoch, boot: peer.boot,
                            context: reply.context, lease: token, clear: result.state == .clear)
            guard result.state == .clear else { throw DesktopAppError.stopUnverified }
        } else {
            // Without desktop control and without the app share, this boot cannot run a managed app.
            guard binding.share == nil, (try? registration(allowHistorical: true)) != nil
            else { throw DesktopAppError.stopUnverified }
            backup = Freeze(permit: permit, vm: binding.vm, connection: epoch, boot: peer.boot,
                            context: nil, lease: nil, clear: true)
            backupLeaseID = token
        }
    }

    // The full release commit for the last guestd before Desktop, embedded in its ping.
    static let knownLegacyGuestBuilds: Set<String> = ["9cff0490a46ffbe92c62d7dd597bb2519a3e05a4"]

    func backupProofStillBound(_ permit: AccountTxn.Permit) -> Bool {
        guard let backup, let runtime, backup.permit == permit, runtime.operation == permit,
              runtime.guest.isConnected, runtime.readyVM == backup.vm, binding?.vm == backup.vm,
              connection == backup.connection, peer?.boot == backup.boot, context == backup.context else { return false }
        guard backup.clear, (try? registration(allowHistorical: true)) != nil else { return false }
        guard backup.lease != nil else {
            return binding?.share == nil && peer?.capabilities.contains(DesktopGuest.controlCapability) == false
        }
        return true
    }

    func revalidateBackup(_ permit: AccountTxn.Permit) async throws {
        guard let backup, backupProofStillBound(permit) else { throw DesktopAppError.stopUnverified }
        if let lease = backup.lease {
            let observed = try await status(.lease(lease))
            guard observed.quiescence?.purpose == .backup, observed.quiescence?.lease == lease,
                  observed.quiescence?.state == .clear, backupProofStillBound(permit)
            else { throw DesktopAppError.stopUnverified }
        }
    }

    func releaseBackup(_ permit: AccountTxn.Permit) async throws {
        guard let token = backupLeaseID else { return }
        guard let runtime, runtime.operation == permit else { throw DesktopAppError.stopUnverified }
        if let backup, backup.lease == nil {
            // No quiesce frame was ever sent for a local proof, so there is nothing to recover remotely.
            let bound = backupProofStillBound(permit)
            self.backup = nil
            backupLeaseID = nil
            guard bound else { throw DesktopAppError.stopUnverified }
            return
        }
        // A failed/lost initial acknowledgement may still have installed the freeze.
        if backup?.connection != connection || backup?.context != context {
            guard context != nil else { throw DesktopAppError.stopUnverified }
            _ = try await send(.quiesce(lease: token, .backup), timeout: 10.5)
        }
        _ = try await send(.release(lease: token))
        backup = nil
        backupLeaseID = nil
    }

    // MARK: Package work

    var packageTimeout: Duration = .seconds(10 * 60)
    private(set) var installing = false
    var installInProgress: Bool {
        if installing { return true }
        guard binding != nil else { return false }
        // A failed job with incomplete packages may still be dirty. guestd can
        // retry it autonomously until reconciliation proves settlement or the VM stops.
        return pendingInstall != nil || expectedPackage != nil
    }

    var pendingInstall: DesktopAppRegistration.Pending? {
        guard let pending = currentInspection().matchedRecord?.pending,
              pending.kind == .install || pending.kind == .upgrade else { return nil }
        return pending
    }

    func recoveryOwner(for pending: DesktopAppRegistration.Pending?, operation: AccountTxn.Permit?) -> AccountTxn.Permit? {
        guard let pending, pending == recoveringInstall, operation?.kind == .desktopApps else { return nil }
        return operation
    }

    var pendingUpgradeForOpen: DesktopAppRegistration? {
        guard let record = currentInspection().matchedRecord, record.pending?.kind == .upgrade else { return nil }
        return record
    }

    /// A cleared registration alone can also mean a failed or missing job.
    private func recoveredInstallation(_ pending: DesktopAppRegistration.Pending,
                                       vm: UUID) throws -> DesktopAppRegistration.Installed {
        try Task.checkCancellation()
        guard let runtime, binding?.vm == vm, runtime.operation == nil, completedInstall == pending,
              packageLease == nil, let record = try? registration(), record.pending == nil,
              let installed = record.apps.first, state?.entry?.install == .installed,
              state?.entry?.version == installed.version, state?.entry?.manifest == installed.digest
        else { throw DesktopAppError.packageFailed }
        return installed
    }

    /// Open can join the boot's reconciliation, but cannot start a job or select a newer release.
    func waitForUpgradeToOpen(_ original: DesktopAppRegistration, diskID: String?) async throws {
        guard let vm = binding?.vm, hasControl, binding?.registration == original, let diskID,
              let pending = original.pending, pending.kind == .upgrade, let previous = original.apps.first
        else { throw DesktopAppError.unavailable }
        try Task.checkCancellation()
        await recoveryTask?.value
        let installed = try recoveredInstallation(pending, vm: vm)
        guard runtime?.config.desktopDiskID == diskID, installed.digest != previous.digest,
              let old = DebianVersion(previous.version), let new = DebianVersion(installed.version), old < new
        else { throw DesktopAppError.packageFailed }
    }

    enum InstallRecovery { case atTarget, earlierVersion }

    /// A reconnect can finish the original job while the user's Open is waiting for control.
    /// Only its successful settlement, including lease release and registration, counts.
    func resumeInstall(_ pending: DesktopAppRegistration.Pending,
                       target: DesktopArtifactStore.Selection) async throws -> InstallRecovery {
        guard let runtime, let vm = binding?.vm, hasControl, runtime.config.desktopDiskID == target.variant.baseDiskID
        else { throw DesktopAppError.unavailable }
        try Task.checkCancellation()
        if let recoveryTask {
            await recoveryTask.value
        } else if try registration().pending == pending {
            try await reconcile()
        }
        let installed = try recoveredInstallation(pending, vm: vm)
        if installed.version == target.app.version, installed.digest == target.variant.manifestDigest {
            return .atTarget
        }
        // The user may have confirmed a newer release than the interrupted job.
        // Only a distinct, strictly older installation can enter a fresh upgrade.
        guard installed.digest != target.variant.manifestDigest,
              let current = DebianVersion(installed.version), let selected = DebianVersion(target.app.version),
              current < selected else { throw DesktopAppError.packageFailed }
        return .earlierVersion
    }

    func install(_ selection: DesktopArtifactStore.Selection,
                 onProgress: (@MainActor @Sendable (DesktopArtifactStore.DownloadProgress) -> Void)? = nil,
                 onInstalling: (@MainActor () -> Void)? = nil) async throws {
        if let pendingInstall, try await resumeInstall(pendingInstall, target: selection) == .atTarget { return }
        guard let runtime, let catalog, let vm = binding?.vm,
              runtime.config.desktopDiskID == selection.variant.baseDiskID, runtime.operation == nil
        else { throw DesktopAppError.unavailable }
        if packageLease != nil || (try? registration())?.pending != nil {
            try await reconcile()
            guard binding?.vm == vm, runtime.operation == nil else { throw DesktopAppError.busy }
        }
        guard !catalog.hasActiveDesktopInstall else { throw DesktopAppError.busy }
        installing = true
        defer {
            installing = false
            if installInProgress { reconcileAfterReconnect() }
        }
        try Task.checkCancellation()
        try await refreshCapabilities(runtime, vm: vm)
        let observed = try await status(nil)
        let app = observed.state.entry
        let kind: DesktopGuest.Kind
        if app?.install == .installed, let version = app?.version,
           let current = DebianVersion(version), let candidate = DebianVersion(selection.app.version), current < candidate {
            kind = .upgrade
        } else if app == nil || app?.install == .absent {
            kind = .install
        } else {
            throw DesktopGuest.Code.notAllowed
        }
        let previous = app?.manifest
        guard admission == .available || (admission == .revoked && kind == .upgrade) else {
            throw DesktopGuest.Code.notAllowed
        }
        final class DownloadPhaseGate: @unchecked Sendable {
            @MainActor var active = true
        }
        let downloadPhase = DownloadPhaseGate()
        defer { downloadPhase.active = false }
        let forwardProgress: (@Sendable (DesktopArtifactStore.DownloadProgress) -> Void)?
        if let onProgress {
            forwardProgress = { @Sendable progress in
                Task { @MainActor in
                    guard downloadPhase.active else { return }
                    onProgress(progress)
                }
            }
        } else {
            forwardProgress = nil
        }
        try Task.checkCancellation()
        try await catalog.cache(selection, replacing: previous, on: runtime.paths.disk(runtime.id), progress: forwardProgress)
        downloadPhase.active = false
        try Task.checkCancellation()
        guard binding?.vm == vm, runtime.operation == nil else { throw DesktopAppError.busy }
        onInstalling?()
        let budget = try catalog.artifacts.cachedBudget(selection, previousDigest: previous)
        try await checkGuestSpace(budget)
        guard binding?.vm == vm, admission == .available || (admission == .revoked && kind == .upgrade),
              runtime.operation == nil, try registration().pending == nil else { throw DesktopAppError.busy }

        let admitted = try catalog.artifacts.admit(selection, previousDigest: previous, disk: runtime.paths.disk(runtime.id)) {
            lease, budget -> (AccountTxn.Permit, DesktopArtifactStore.BundleLease, DesktopSpaceBudget) in
            guard let permit = runtime.beginOperation(.desktopApps) else { throw DesktopAppError.busy }
            return (permit, lease, budget)
        }
        defer { runtime.finishOperation(admitted.0) }
        do {
            try await executePackage(kind, permit: admitted.0, selection: selection, artifact: admitted.1, budget: admitted.2)
        } catch DesktopGuest.Code.insufficientSpace {
            throw DesktopSpaceFailure.accountSpace(requiredBytes: budget.guestBytes,
                                                   requiredInodes: budget.guestInodes,
                                                   shortfall: .bytesAndInodes)
        }
    }

    func reconcile() async throws {
        guard let runtime, let permit = runtime.beginOperation(.desktopApps) else { throw DesktopAppError.busy }
        defer { runtime.finishOperation(permit) }
        try await reconcilePending(owner: permit)
    }

    func operationFinished() {
        guard deferredReconcile else { return }
        deferredReconcile = false
        reconcileAfterReconnect()
    }

    private func reconcileAfterReconnect() {
        guard let vm = binding?.vm, context != nil, recoveryTask == nil,
              packageLease != nil || (try? registration())?.pending != nil else { return }
        guard runtime?.operation == nil else { deferredReconcile = true; return }
        recoveryTask = Task { [weak self] in
            guard let self, self.binding?.vm == vm, !Task.isCancelled else { return }
            defer {
                if self.binding?.vm == vm {
                    self.recoveringInstall = nil
                    self.recoveryTask = nil
                }
            }
            guard self.runtime?.operation == nil else { self.deferredReconcile = true; return }
            self.recoveringInstall = self.pendingInstall
            try? await self.reconcile()
        }
    }

    func uninstall() async throws {
        guard let runtime, let permit = runtime.beginOperation(.desktopApps) else { throw DesktopAppError.busy }
        defer { runtime.finishOperation(permit) }
        let wasStopped = runtime.vmState == .stopped
        do {
            if wasStopped {
                try await runtime.startDesktopMaintenance(owner: permit)
            }
            await helloTask?.value
            try await reconcilePending(owner: permit)
            if context == nil, let peer, binding?.share == nil, Self.knownLegacyGuestBuilds.contains(peer.build ?? ""),
               try registration(allowHistorical: true).neverAdmitted {
                // A proven never-admitted golden disk with a known old guest cannot have managed apps.
            } else {
                let snapshot = try await status(nil)
                switch snapshot.state.entry?.install ?? .absent {
                case .installed:
                    try await executePackage(.uninstall, permit: permit, selection: nil, artifact: nil, budget: nil)
                case .absent:
                    guard runtime.operation == permit else { throw DesktopAppError.busy }
                    var record = try registration(allowHistorical: true)
                    record.apps = []
                    try record.write(in: runtime.paths.accountDir(runtime.id), root: runtime.paths.root)
                    recordWrittenRegistration(record)
                case .incomplete, .unknown: throw DesktopAppError.packageFailed
                }
            }
        } catch {
            if wasStopped { await runtime.stopForBackup(owner: permit) }
            throw error
        }
        if wasStopped { await runtime.stopForBackup(owner: permit) }
    }

    private func executePackage(_ kind: DesktopGuest.Kind, permit: AccountTxn.Permit,
                                selection: DesktopArtifactStore.Selection?, artifact: DesktopArtifactStore.BundleLease?,
                                budget: DesktopSpaceBudget?) async throws {
        guard let runtime, let vm = binding?.vm, runtime.operation == permit else { throw DesktopAppError.busy }
        let id = DesktopGuest.newID()
        // The v1 record persists only job_id. Use the same token for the freeze so
        // recovery can rebind it even when the in-memory lease was lost.
        let lease = id
        packageLease = (id, artifact)
        expectedPackage = selection.map { (id, $0.authorization) }
        packageRevoked = false
        gate.invalidate()
        defer { publish() }
        let command: DesktopGuest.Package
        let record: DesktopAppRegistration
        let ticket: @Sendable () -> Bool
        do {
            await updateTask?.value
            let frozen = try await send(.quiesce(lease: lease, .package), timeout: 10.5)
            guard case .quiescence(let result) = frozen.payload, result.state == .clear else {
                throw DesktopGuest.Code.busy
            }
            if let budget {
                try await checkGuestSpace(budget)
            }
            let proof = try await status(.lease(lease))
            guard proof.quiescence?.purpose == .package, proof.quiescence?.state == .clear,
                  binding?.vm == vm, runtime.operation == permit else { throw DesktopAppError.stopUnverified }
            var fresh = try registration(allowHistorical: kind == .uninstall)
            guard fresh.pending == nil else { throw DesktopAppError.busy }
            if let selection {
                try await syncPolicy(installOwner: permit)
                guard let generation = acknowledgedPolicy, !packageRevoked, deviceAdmission == .available,
                      let expiry = DesktopAppRules.date(selection.authorization.expiresAt), Date() < expiry
                else { throw DesktopGuest.Code.authorizationExpired }
                command = kind == .install ? .install(policy: generation, selection.authorization)
                    : .upgrade(policy: generation, selection.authorization)
            } else {
                command = .uninstall
            }
            guard binding?.vm == vm, runtime.operation == permit else { throw DesktopAppError.busy }
            if let budget {
                try Task.checkCancellation()
                let required = try DesktopArtifactStore.hostRequiredBytes(budget.hostGrowth, target: .accountDisk)
                try checkHostSpace(runtime.paths.disk(runtime.id), bytes: required, target: .accountDisk)
            }
            ticket = kind == .uninstall ? gate.ticket() : launchTicket()
            fresh.neverAdmitted = false
            fresh.pending = .init(jobID: id, kind: kind)
            try fresh.write(in: runtime.paths.accountDir(runtime.id), root: runtime.paths.root)
            recordWrittenRegistration(fresh)
            record = fresh
        } catch {
            // No package request has reached the writer yet.
            if runtime.operation == permit, binding?.vm == vm {
                try? await releasePackageLease()
            }
            throw error
        }

        let deadline = ContinuousClock.now.advanced(by: packageTimeout)
        let expiry = selection.flatMap { DesktopAppRules.date($0.authorization.expiresAt) }
        let refusal: DesktopGuest.Code?
        do {
            _ = try await send(.package(job: id, lease: lease, command), timeout: 10, admit: {
                ticket() && (expiry.map { Date() < $0 } ?? true)
            })
            refusal = nil
        } catch GuestChannel.DesktopRequestFailure.notSent {
            try await finishPackage(record, owner: permit, vm: vm)
            throw expiry.map({ Date() >= $0 }) == true ? DesktopGuest.Code.authorizationExpired : DesktopGuest.Code.notAllowed
        } catch GuestChannel.DesktopRequestFailure.rejected(let code) {
            // A refusal can arrive after a failed journal fsync. Check the original ID
            // before deciding that the guest has no work to settle.
            refusal = code
        } catch {
            // A missing or malformed ACK says nothing about the guest's journal.
            refusal = nil
        }
        let succeeded = try await reconcilePending(owner: permit, deadline: deadline)
        guard succeeded else {
            if let refusal { throw refusal }
            throw DesktopAppError.packageFailed
        }
    }

    private static func remaining(until deadline: ContinuousClock.Instant) -> TimeInterval? {
        let duration = ContinuousClock.now.duration(to: deadline).components
        let value = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        return value > 0 ? value : nil
    }

    /// Returns true only for a journaled job with a verified successful result.
    @discardableResult
    private func reconcilePending(owner: AccountTxn.Permit,
                                  deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(10 * 60))) async throws -> Bool {
        guard let runtime, runtime.operation == owner, let vm = binding?.vm else { throw DesktopAppError.busy }
        let record = try registration(allowHistorical: true)
        guard let pending = record.pending else {
            if packageLease != nil { try await releasePackageLease() }
            return false
        }
        var deadline = deadline
        while let remaining = Self.remaining(until: deadline) {
            try Task.checkCancellation()
            guard binding?.vm == vm, runtime.operation == owner else { throw DesktopAppError.busy }
            let observed: DesktopGuest.Status?
            do {
                observed = try await status(.job(pending.jobID), timeout: min(remaining, 2))
            } catch GuestChannel.DesktopRequestFailure.rejected(.invalidRequest) {
                try await settleMissingJob(record, jobID: pending.jobID, owner: owner, vm: vm)
                return false
            } catch {
                observed = nil
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw DesktopAppError.packageFailed }
            if let observed, let job = observed.job, job.kind == pending.kind {
                // Recovery must still be able to record what was installed while offline.
                if installing, job.state == .succeeded, packageRevoked || !canUseNetwork {
                    throw DesktopAppError.packageFailed
                }
                switch job.state {
                case .succeeded where pending.kind != .uninstall && observed.state.entry?.install == .incomplete:
                    // guestd persists success before clearing active_job. Poll the same job
                    // until its version is visible, never extending either deadline.
                    deadline = min(deadline, .now.advanced(by: .seconds(5)))
                case .succeeded, .failed:
                    let entry = observed.state.entry
                    let apps: [DesktopAppRegistration.Installed]
                    if let entry, entry.install == .installed, let version = entry.version, let digest = entry.manifest {
                        if job.state == .succeeded, pending.kind == .uninstall { throw DesktopAppError.packageFailed }
                        if job.state == .succeeded, let expected = expectedPackage?.authorization,
                           expected.appVersion != version || expected.manifestDigest != digest {
                            throw DesktopAppError.packageFailed
                        }
                        apps = [.init(version: version, digest: digest)]
                    } else if (entry == nil || entry?.install == .absent),
                              job.state == .failed || pending.kind == .uninstall {
                        apps = []
                    } else {
                        throw DesktopAppError.packageFailed
                    }
                    try await finishPackage(record, owner: owner, vm: vm, apps: apps)
                    if job.state == .failed { throw DesktopAppError.packageFailed }
                    if pending.kind != .uninstall { completedInstall = pending }
                    return true
                case .accepted, .running, .unknown: break
                }
            }
            let nextCheck = ContinuousClock.now.advanced(by: .milliseconds(500))
            try await Task.sleep(until: min(deadline, nextCheck), clock: .continuous)
        }
        throw DesktopAppError.packageFailed
    }

    private func settleMissingJob(_ record: DesktopAppRegistration, jobID: String,
                                  owner: AccountTxn.Permit, vm: UUID) async throws {
        // A missing journal entry alone cannot establish that dpkg is settled. Refresh the
        // session, then ask for both a package freeze and an authoritative installed state.
        _ = try await status(nil, timeout: 2)
        _ = try packageRegistration(record, owner: owner, vm: vm)
        if packageLease == nil { packageLease = (jobID, nil) }
        let lease = packageLease?.id ?? jobID
        let epoch = connection
        let frozen = try await send(.quiesce(lease: lease, .package), timeout: 10.5)
        guard case .quiescence(let firstProof) = frozen.payload, firstProof.state == .clear else {
            throw DesktopAppError.stopUnverified
        }
        let actual = try await status(.lease(lease), timeout: 2)
        guard connection == epoch, context == frozen.context, actual.quiescence?.purpose == .package,
              actual.quiescence?.state == .clear else { throw DesktopAppError.stopUnverified }

        let apps: [DesktopAppRegistration.Installed]
        if let entry = actual.state.entry, entry.install == .installed,
           let version = entry.version, let digest = entry.manifest {
            apps = [.init(version: version, digest: digest)]
        } else if actual.state.entry == nil || actual.state.entry?.install == .absent {
            apps = []
        } else {
            throw DesktopAppError.packageFailed
        }
        try await finishPackage(record, owner: owner, vm: vm, apps: apps, renewLease: false)
    }

    private func packageRegistration(_ record: DesktopAppRegistration, owner: AccountTxn.Permit,
                                     vm: UUID) throws -> DesktopAppRegistration {
        guard runtime?.operation == owner, binding?.vm == vm else { throw DesktopAppError.busy }
        let current = try registration(allowHistorical: true)
        guard current.matches(record), current.pending == record.pending else { throw DesktopAppError.corruptState }
        return current
    }

    private func finishPackage(_ record: DesktopAppRegistration, owner: AccountTxn.Permit, vm: UUID,
                               apps: [DesktopAppRegistration.Installed]? = nil, renewLease: Bool = true) async throws {
        guard let runtime else { throw DesktopAppError.busy }
        _ = try packageRegistration(record, owner: owner, vm: vm)
        try await releasePackageLease(renew: renewLease)
        var current = try packageRegistration(record, owner: owner, vm: vm)
        if let apps { current.apps = apps }
        current.pending = nil
        try current.write(in: runtime.paths.accountDir(runtime.id), root: runtime.paths.root)
        recordWrittenRegistration(current)
    }

    private func releasePackageLease(renew: Bool = true) async throws {
        if let packageLease {
            // Re-establish the same freeze when an ACK or the control connection was lost.
            if renew { _ = try await send(.quiesce(lease: packageLease.id, .package), timeout: 10.5) }
            _ = try await send(.release(lease: packageLease.id))
        }
        packageLease = nil
        expectedPackage = nil
        packageRevoked = false
    }

    private func checkHostSpace(_ url: URL, bytes: UInt64, target: DesktopSpaceFailure.HostTarget) throws {
        if let artifacts = catalog?.artifacts {
            try artifacts.checkHostDiskSpace(url, bytes: bytes, target: target)
        } else {
            try DesktopArtifactStore.requireDiskSpace(url, bytes: bytes, target: target)
        }
    }

    private func checkGuestSpace(_ budget: DesktopSpaceBudget) async throws {
        try await checkGuestSpace(bytes: budget.guestBytes, inodes: budget.guestInodes)
    }

    func recheckCapacity(_ failure: DesktopSpaceFailure) async throws {
        guard let runtime else { throw DesktopAppError.unavailable }
        switch failure {
        case .macSpace(let requiredBytes, let target),
             .checkFailed(target: .host(let target, let requiredBytes)):
            let url = target == .cache ? runtime.paths.root : runtime.paths.disk(runtime.id)
            try checkHostSpace(url, bytes: requiredBytes, target: target)
        case .accountSpace(let requiredBytes, let requiredInodes, _),
             .checkFailed(target: .account(let requiredBytes, let requiredInodes)):
            guard runtime.vmState == .running, runtime.operation == nil else { throw DesktopAppError.busy }
            try await checkGuestSpace(bytes: requiredBytes, inodes: requiredInodes)
        }
    }

    static let guestSpaceCheckScript = """
    import os, sys
    try:
        with open('/proc/self/mountinfo', encoding='utf-8') as stream:
            ext4 = any(line.split(' - ', 1)[0].split()[4] == '/' and
                       line.split(' - ', 1)[1].split()[0] == 'ext4' for line in stream)
        if not ext4:
            sys.exit(2)
        space = os.statvfs('/')
        if space.f_frsize <= 0:
            sys.exit(2)
        available = space.f_frsize * space.f_bavail
        if sys.argv[1] == 'free':
            tenths = available * 10 // (1 << 30)
            sys.exit(20 + tenths if tenths < 50 else 60 + min(tenths // 5, 60))
        need_bytes = int(sys.argv[1])
        need_inodes = int(sys.argv[2])
        low_bytes = available < need_bytes
        low_inodes = space.f_favail < need_inodes
        if low_bytes and low_inodes:
            sys.exit(12)
        if low_bytes:
            sys.exit(10)
        if low_inodes:
            sys.exit(11)
        sys.exit(0)
    except Exception:
        sys.exit(2)
    """

    private func runGuestSpaceCheck(_ arguments: [String]) async throws -> Int32 {
        guard let runtime else { throw DesktopAppError.unavailable }
        let command = ["/usr/bin/python3", "-I", "-c", Self.guestSpaceCheckScript] + arguments
        if let guestSpaceExec { return try await guestSpaceExec(runtime, command, 5) }
        return try await runtime.execGuest(command, timeout: 5)
    }

    nonisolated static let guestFreeReadingLimit: UInt64 = 30 << 30

    /// GuestExec discards stdout. Reserve 20...69 for tenths below 5 GiB and 70...120 for
    /// half-GiB steps up to 30 GiB. Round down and keep clear of command errors and signal exits.
    func guestFreeBytes() async -> UInt64? {
        guard let code = try? await runGuestSpaceCheck(["free"]), (20...120).contains(code) else { return nil }
        let tenths = code < 70 ? code - 20 : (code - 60) * 5
        return UInt64(tenths) * (1 << 30) / 10
    }

    private func checkGuestSpace(bytes: UInt64, inodes: UInt64) async throws {
        let code: Int32
        do {
            code = try await runGuestSpaceCheck([String(bytes), String(inodes)])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw DesktopSpaceFailure.checkFailed(target: .account(requiredBytes: bytes, requiredInodes: inodes))
        }
        switch code {
        case 0:
            return
        case 10:
            throw DesktopSpaceFailure.accountSpace(requiredBytes: bytes, requiredInodes: inodes, shortfall: .bytes)
        case 11:
            throw DesktopSpaceFailure.accountSpace(requiredBytes: bytes, requiredInodes: inodes, shortfall: .inodes)
        case 12:
            throw DesktopSpaceFailure.accountSpace(requiredBytes: bytes, requiredInodes: inodes, shortfall: .bytesAndInodes)
        default:
            throw DesktopSpaceFailure.checkFailed(target: .account(requiredBytes: bytes, requiredInodes: inodes))
        }
    }
}

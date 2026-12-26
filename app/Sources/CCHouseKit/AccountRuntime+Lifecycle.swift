import AppKit
import CCHCore
import CCHGateway
import Foundation
@preconcurrency import Virtualization

// VM lifecycle engine: start, guest startup confirmation, graceful and hard stop, the writable-disk
// stop proof (`stopWedged`, `MediaOccupancy`) and teardown. Main actor only; VZ callbacks hop back
// here and are matched against the live machine before they change anything.

extension AccountRuntime {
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
        /// Graceful ACPI request; a no-op when the target cannot request a stop.
        let requestStop: @MainActor () -> Void

        init(id: ObjectIdentifier,
             state: @escaping @MainActor () -> VZVirtualMachine.State,
             canStop: @escaping @MainActor () -> Bool,
             stop: @escaping @MainActor (@escaping @Sendable (Error?) -> Void) -> Void,
             requestStop: @escaping @MainActor () -> Void = {}) {
            self.id = id
            self.state = state
            self.canStop = canStop
            self.stop = stop
            self.requestStop = requestStop
        }

        init(_ machine: VZVirtualMachine) {
            nonisolated(unsafe) let target = machine
            self.id = ObjectIdentifier(machine)
            self.state = { target.state }
            self.canStop = { target.canStop }
            self.stop = { completion in
                target.stop { error in completion(error) }
            }
            self.requestStop = {
                if target.canRequestStop { try? target.requestStop() }
            }
        }
    }

    nonisolated static let gracefulStopGrace: TimeInterval = 12
    /// Chromium can exit on logind PrepareForShutdown before its 2.5 s batched session
    /// write lands. Allow one write cycle after closing the upstream gate, before ACPI.
    nonisolated static let acpiDelayAfterNetworkPause: TimeInterval = 2.6
    nonisolated static let hardStopRetrySeconds: TimeInterval = 10
    nonisolated static let hardStopRetryLimit: Duration = .seconds(10)
    nonisolated static let quitNetworkDrainLimit: TimeInterval = 2
    nonisolated static let provisioningVMUnstopped = "系统组件准备的虚拟机未能停止，请重启 cchouse"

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
        browserPoweroffGeneration = nil
        vmState = .starting
        pendingHostPath = nil
        hostOutageReason = nil
        gatewayFlushFailed = false
        networkError = nil
        clearInitialConnect()
        pendingConnectProbe = nil
        clearPendingAcceptedIP()
        clearPendingExitConfirmation()
        clearSocksAuthRejectionStreak()
        netGate.open()
        guiReady = false
        resetClaudeQuery()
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

    func cancelPendingStartYield(error: Error) {
        guard let pending = pendingStartYield else { return }
        pendingStartYield = nil
        pending.task.cancel()
        if vm == nil && vmState == .starting {
            vmState = .stopped
            bootText = nil
            applyDeferredDesktopGrant()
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
               lowSpaceConfirmed: Bool = false,
               completion: ((Result<Void, Error>) -> Void)? = nil) {
        startImpl(displayPixels: displayPixels, bootText: bootLabel, owner: owner,
                  bootNetworkOverride: bootNetworkOverride, desktopMaintenance: desktopMaintenance,
                  bootPurpose: bootPurpose, skipUpgrade: false, lowSpaceConfirmed: lowSpaceConfirmed, completion: completion)
    }

    func startImpl(displayPixels: CGSize?, bootText bootLabel: String?,
                           owner: OperationPermit?, bootNetworkOverride: NetworkMode?,
                           desktopMaintenance: Bool,
                           bootPurpose: VMBootPurpose,
                           skipUpgrade: Bool, lowSpaceConfirmed: Bool = false,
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
        // This is a cold boot. Running sessions and waiters above must remain usable.
        let free = store.availableBytes(paths.disk(id)) ?? store.availableBytes(paths.accountsDir)
        if let free, free < HostDiskSpaceGuard.criticalBytes, !lowSpaceConfirmed {
            completion?(.failure(RuntimeError(HostDiskSpaceGuard.startRefusal)))
            return
        }
        if needsYieldBeforeStartVM() {
            lastError = nil
            networkError = nil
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
                self.applyDeferredDesktopGrant()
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
                               lowSpaceConfirmed: lowSpaceConfirmed, completion: fanout)
            }
            pendingStartYield = PendingStartYield(id: yieldID, bootNetworkOverride: bootNetworkOverride,
                                                  bootPurpose: bootPurpose, skipUpgrade: skipUpgrade,
                                                  task: task, waiters: completion.map { [$0] } ?? [])
            return
        }
        lastError = nil
        networkError = nil
        do {
            config = try store.load(id)
            let directory = paths.accountDir(id)
            let ordinary = owner == nil && bootNetworkOverride == nil && !desktopMaintenance
            if ordinary { applyDeferredDesktopGrant() }
            let inspection = ordinary ? store.prepareDesktopRegistration(id)
                : DesktopAppRegistration.inspect(in: directory, disk: paths.disk(id), root: paths.root)
            if ordinary, inspection == .unreadable,
               case .matched = DesktopAppRegistration.inspect(in: directory, disk: paths.disk(id), root: paths.root) {
                lastError = "无法保存桌面应用登记，请检查磁盘空间和写入权限后重试。"
            }
            if !skipUpgrade, ordinary, (free ?? .max) >= HostDiskSpaceGuard.warningEnterBytes,
               beginUpgradeIfReady(registration: inspection, displayPixels: displayPixels, bootLabel: bootLabel,
                                   bootPurpose: bootPurpose, completion: completion) { return }
            if hostMemoryPressure() == .critical {
                throw VMResourceError.criticalMemoryPressure
            }
            if ordinary { recordFolderVolumes() }
            let media = try? DesktopDiskIdentity(disk: paths.disk(id))
            var registration = inspection.matchedRecord
            let effectivePurpose = VMResourcePlan.effectivePurpose(
                requested: inspection.permitsDevice ? bootPurpose : .standard,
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
            if inspection.permitsDevice, !desktopMaintenance, bootNetworkOverride == nil,
               config.desktopDiskID.map(PluginRules.validDigest) == true,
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
                                                 authorizedDesktopDisk: desktopPermit != nil && matchedRegistration?.neverAdmitted == false ? media : nil,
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
            if let secret { connectNetwork(secret: secret, userInitiated: false, initialIntent: true) }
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
            guard force || owner == operation || (owner == nil && canCancelBrowser) else { return false }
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
            scheduleGracefulStop(target, grace: stopGraceForTesting ?? Self.gracefulStopGrace)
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
        scheduleGracefulStop(StopTarget(machine), grace: Self.gracefulStopGrace)
        return true
    }

    /// The upstream gate and interaction admission are already closed. Requests ACPI (deferred while the browser is
    /// up) and keeps the hard-stop deadline measured from the stop request itself.
    private func scheduleGracefulStop(_ target: StopTarget, grace: TimeInterval) {
        let deadline = DispatchTime.now() + grace
        var delay: TimeInterval = 0
        if guiReady {
            delay = Self.acpiDelayAfterNetworkPause
            #if DEBUG
            if let override = acpiDelayForTesting { delay = override }
            #endif
            delay = min(delay, grace)
        }
        if delay <= 0 {
            target.requestStop()
        } else {
            // Overlap normal quit with the existing session-save window. Starting at
            // its end lets logind interrupt a busy browser before cookies reach disk.
            let earliest = DispatchTime.now() + delay
            let limit = min(earliest + 0.5, deadline)
            let request: @MainActor @Sendable () -> Void = { [weak self] in
                guard self?.canRequestACPI(target, before: deadline) == true else { return }
                target.requestStop()
            }
            let now = DispatchTime.now()
            if guest.isConnected, browserPoweroffGeneration == guest.connectionGeneration, now < limit {
                let remaining = Double(limit.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9
                guest.send(.chromiumPreparePoweroff, timeout: remaining, admit: { DispatchTime.now() < limit }) { _ in
                    // GuestChannel completes exactly once, including on failure or disconnect.
                    if DispatchTime.now() >= earliest { request() }
                    else { DispatchQueue.main.asyncAfter(deadline: earliest, execute: request) }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: earliest, execute: request)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            self?.finishStoppingTarget(target)
        }
    }

    private func canRequestACPI(_ target: StopTarget, before deadline: DispatchTime) -> Bool {
        isCurrentStopTarget(target) && vmState == .stopping && !stopWedged &&
            hardStopDeadline == nil && !hardStopInFlight && DispatchTime.now() < deadline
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
    var stopClaimOwner: OperationPermit? {
        operation ?? pluginEdit?.permit ?? pluginPermitAfterStop ?? exitOwnerSnapshot
    }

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

    /// Whether a VZ callback is about the live VM (not an earlier instance this runtime already replaced).
    func isCurrent(_ machine: ObjectIdentifier) -> Bool {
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
        resetClaudeQuery()
        cancelWakeClockSync()
        let stoppedVM = readyVM
        readyVM = nil
        healthTimer?.invalidate(); healthTimer = nil
        statusTimer?.invalidate(); statusTimer = nil
        browserOpened = false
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
        clearInitialConnect()
        pendingConnectProbe = nil
        clearPendingAcceptedIP()
        clearPendingExitConfirmation()
        clearSocksAuthRejectionStreak()
        holdForUser = false
        networkError = nil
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
        // A stop owned by another operation defers this until its permit is released.
        applyDeferredDesktopGrant()
        // Last: a waiter may start the next VM (restart).
        let stopped = stopWaiters
        stopWaiters.removeAll()
        stopped.forEach { $0() }
    }

    func flushStartWaiters(for instance: UUID, _ r: Result<Void, Error>) {
        let w = startWaiters.removeValue(forKey: instance) ?? []
        w.forEach { $0(r) }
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
}

import CCHCore
import Foundation
@preconcurrency import Virtualization

// Fixed-node binding: revoke the running generation, commit the node through the store, then reopen
// a new network generation on the same VM or restart a NAT VM onto the gateway.

extension AccountRuntime {
    struct BoundNodeStartupError: Error, CustomStringConvertible {
        let cause: Error
        var description: String { "已绑定网络，启动失败：\(cause)" }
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
        // The permit cuts a NAT guest's external sessions for good, so refuse for space before taking it.
        if willRestartWhenApplyingNode, let free = store.availableBytes(paths.disk(id)),
           free < HostDiskSpaceGuard.criticalBytes {
            throw RuntimeError(HostDiskSpaceGuard.maintenanceRefusal)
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
        clearPendingAcceptedIP()
        clearPendingExitConfirmation()
        if pendingHostPath?.satisfied == false {
            networkError = "网络设置已保存，等待这台 Mac 重新联网。"
            return
        }
        pendingHostPath = nil
        hostOutageReason = nil
        networkError = nil
        hostRevocation.endOutage(expectedHostEpoch: hostEpoch)
        connectNetwork(secret: secret, userInitiated: false, hostEpoch: hostEpoch, initialIntent: true)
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
            applyDeferredDesktopGrant(afterBinding: permit)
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
        pendingConnectProbe = nil
        clearPendingAcceptedIP()
        clearPendingExitConfirmation()
        markNodeReplaced()
        config = committed
    }
}

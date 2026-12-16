import CCHCore
import CCHGateway
import Foundation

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
    var gateway: Gateway?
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

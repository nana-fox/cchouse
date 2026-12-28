import CCHCore
import CCHGateway
import Foundation

// Network isolation and revocation engine: host path outages, gateway arming and callbacks, Xray
// connect and reconnect, exit-IP rechecks and the degraded-network banner.
//
// Revocation stays synchronous: `NetGate` and `HostRevocationHandle` are called directly on the main
// actor or on `gatewayQueue`, never through an asynchronous event stream.

extension AccountRuntime {
    final class DiagnosticsRefreshCoalescer: @unchecked Sendable {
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

    nonisolated static let defaultGatewayHealthPollInterval: TimeInterval = 5.0

    var recentXrayFailures: XrayDiagnostics.RecentFailureSummary { xray.recentFailures }
    var isDegradedNetworkBannerDismissed: Bool { dismissedDegradedBannerGeneration == nodeReplacementGeneration }

    func dismissDegradedNetworkBanner() {
        dismissedDegradedBannerGeneration = nodeReplacementGeneration
    }

    private var effectiveGatewayHealthPollInterval: TimeInterval {
        #if DEBUG
        if let override = gatewayHealthPollIntervalForTesting { return max(0.01, override) }
        #endif
        return Self.defaultGatewayHealthPollInterval
    }

    /// True only when this fixed-node account has a live online gateway session (covers both Xray
    /// and direct SOCKS5 nodes with zero network heartbeats).
    var isGatewayHealthPollingEligible: Bool {
        vmState == .running
            && bootedMode == .fixedNode
            && mode == .fixedNode
            && netConnected
            && !NodeWizard.needsBinding(self)
            && gateway != nil
            && readyVM != nil
            && arming.armedEpoch != nil
            && armedGeneration == netGeneration
            && netGate.forwardingIsCurrent(netGeneration)
            && !gatewayFlushFailed
            && pendingHostPath == nil
    }

    /// Idempotently reconciles the single per-account gateway health-stats polling timer across
    /// both `vmState` and `netConnected` transitions (safe whether `.connected` precedes `.running`
    /// or vice versa).
    func reconcileGatewayHealthPolling() {
        guard isGatewayHealthPollingEligible else {
            stopGatewayHealthPolling()
            return
        }
        guard gatewayHealthPollTimer == nil else { return }
        #if DEBUG
        gatewayHealthPollStartCountForTesting += 1
        #endif
        gatewayHealthPollTimer = mainTimer(withTimeInterval: effectiveGatewayHealthPollInterval, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            self.pollGatewayHealthStatsOnce()
        }
        pollGatewayHealthStatsOnce()
    }

    /// Resets gateway health polling state, evaluator state, and observability cache.
    /// Records `gateway_weak_reset` once if gateway degradation was active.
    private func resetGatewayHealthState(stopTimer: Bool = true) {
        if stopTimer {
            gatewayHealthPollTimer?.invalidate()
            gatewayHealthPollTimer = nil
            gatewayHealthPollInFlight = nil
        }
        let wasDegraded = gatewayNetworkDegraded
        gatewayWeakNetworkState = nil
        observedGatewayStatsGeneration = nil
        gatewayHealthSnapshotCache = nil
        gatewayHealthPollFailureCount = 0
        gatewayHealthGenerationMismatchCount = 0
        gatewayNetworkDegraded = false
        if wasDegraded {
            networkLog.record(.gatewayWeakReset)
        }
    }

    func stopGatewayHealthPolling() {
        let wasDegraded = gatewayNetworkDegraded
        resetGatewayHealthState(stopTimer: true)
        if wasDegraded {
            refreshNetworkDegraded()
        }
    }

    /// Issues at most one in-flight read-only `Gateway.healthStats()` fetch per account (busy skips sample).
    func pollGatewayHealthStatsOnce() {
        guard isGatewayHealthPollingEligible,
              let gateway,
              let vmID = readyVM,
              let armingEpoch = arming.armedEpoch else {
            stopGatewayHealthPolling()
            return
        }
        guard gatewayHealthPollInFlight == nil else { return }

        let generation = netGeneration
        let token = GatewayHealthPollToken(
            token: UUID(),
            gatewayID: ObjectIdentifier(gateway),
            vmID: vmID,
            armingEpoch: armingEpoch,
            netGeneration: generation
        )
        gatewayHealthPollInFlight = token

        #if DEBUG
        if let override = fetchGatewayHealthStatsForTesting {
            override(gateway) { [weak self] result in
                DispatchQueue.main.async {
                    self?.handleGatewayHealthStatsResult(result, for: token)
                }
            }
            return
        }
        #endif
        gateway.healthStats(deliverOn: .main) { [weak self] result in
            MainActor.assumeIsolated {
                self?.handleGatewayHealthStatsResult(result, for: token)
            }
        }
    }

    /// Consumes a gateway health-stats snapshot only if the exact same live online session and
    /// in-flight poll token are still current; late snapshots are silently discarded without
    /// clearing a newer poll's in-flight marker or marking a new session degraded.
    func handleGatewayHealthStatsResult(
        _ result: Result<Gateway.HealthStats, Gateway.Failure>,
        for token: GatewayHealthPollToken
    ) {
        guard gatewayHealthPollInFlight == token else { return }
        gatewayHealthPollInFlight = nil

        guard isGatewayHealthPollingEligible,
              let currentGateway = gateway,
              ObjectIdentifier(currentGateway) == token.gatewayID,
              readyVM == token.vmID,
              arming.armedEpoch == token.armingEpoch,
              armedGeneration == token.netGeneration,
              netGeneration == token.netGeneration,
              netGate.forwardingIsCurrent(token.netGeneration) else {
            if !isGatewayHealthPollingEligible {
                stopGatewayHealthPolling()
            }
            return
        }

        guard case .success(let stats) = result else {
            gatewayHealthPollFailureCount &+= 1
            return
        }
        if let expectedGen = observedGatewayStatsGeneration {
            // Lock this active online session to its first observed non-zero Rust generation:
            // discard any backwards or jumped cross-generation snapshot without mutating state.
            guard stats.generation == expectedGen else {
                gatewayHealthGenerationMismatchCount &+= 1
                return
            }
        } else if stats.generation != 0 {
            observedGatewayStatsGeneration = stats.generation
        }

        let previousState = gatewayWeakNetworkState
        let evaluation = GatewayWeakNetworkEvaluator.evaluate(
            stats: stats,
            previous: previousState
        )
        let sameGeneration = previousState?.generation == stats.generation
        let wasDegraded = sameGeneration ? (previousState?.isDegraded ?? false) : false
        let previousCutoff = sameGeneration ? (previousState?.recoveredAfterSeq ?? 0) : 0
        let nowDegraded = evaluation.state.isDegraded

        if !sameGeneration, previousState?.isDegraded == true {
            networkLog.record(.gatewayWeakReset)
        }
        if !wasDegraded && nowDegraded {
            networkLog.record(.gatewayWeakOn)
        } else if wasDegraded && !nowDegraded {
            if evaluation.state.recoveredAfterSeq > previousCutoff {
                networkLog.record(.gatewayWeakOffActive)
            } else {
                networkLog.record(.gatewayWeakOffWindow)
            }
        }

        gatewayWeakNetworkState = evaluation.state
        gatewayNetworkDegraded = nowDegraded
        gatewayHealthSnapshotCache = GatewayHealthSnapshotCache(
            stats: stats,
            evaluation: evaluation,
            acceptedAt: currentMonotonicNow()
        )
        refreshNetworkDegraded()
    }

    /// Pure-value sanitized diagnostics snapshot built from the cached accepted gateway poll
    /// plus live dual-source degraded & dismissal flags (zero FFI, zero `@Published` writes).
    /// Synchronously re-verifies live online polling eligibility (including off-main `netGate`
    /// revocation) so an export taken in the revocation-to-main-actor cleanup window never
    /// exposes a stale cached snapshot.
    func gatewayWeakNetworkDiagnostics() -> GatewayWeakNetworkDiagnostics? {
        guard mode == .fixedNode,
              isGatewayHealthPollingEligible,
              netGate.acceptsTraffic,
              gateway?.hasFlushFailed != true,
              !hostRevocation.isFlushFailed(for: readyVM) else {
            return nil
        }
        let snapshot: GatewayWeakNetworkDiagnostics.Snapshot? = gatewayHealthSnapshotCache.map { cache in
            let elapsed = cache.acceptedAt.duration(to: currentMonotonicNow())
            return GatewayWeakNetworkDiagnostics.Snapshot(
                generation: cache.generation,
                totalRounds: cache.totalRounds,
                lastAdmitMs: cache.lastAdmitMs,
                recoveredAfterSeq: cache.recoveredAfterSeq,
                activeSlowColdCount: cache.activeSlowColdCount,
                nextWindowExpiryMs: cache.nextWindowExpiryMs,
                snapshotAgeMs: Self.nonNegativeMilliseconds(elapsed),
                windowSampleCount: cache.windowSampleCount,
                earliestSeq: cache.earliestSeq,
                truncated: cache.truncated,
                samples: cache.samples
            )
        }
        guard snapshot != nil
            || gatewayHealthPollFailureCount > 0
            || gatewayHealthGenerationMismatchCount > 0
            || gatewayNetworkDegraded
            || xrayNetworkDegraded
            || networkDegraded else {
            return nil
        }
        return GatewayWeakNetworkDiagnostics(
            gatewayDegraded: gatewayNetworkDegraded,
            xrayDegraded: xrayNetworkDegraded,
            effectiveDegraded: networkDegraded,
            bannerDismissed: isDegradedNetworkBannerDismissed,
            pollFailureCount: gatewayHealthPollFailureCount,
            generationMismatchCount: gatewayHealthGenerationMismatchCount,
            snapshot: snapshot
        )
    }

    private nonisolated static func nonNegativeMilliseconds(_ duration: Duration) -> UInt64 {
        guard duration > .zero else { return 0 }
        let (seconds, attoseconds) = duration.components
        let sec = UInt64(max(0, seconds))
        let msFromAtto = UInt64(max(0, attoseconds) / 1_000_000_000_000_000)
        let (secMs, mulOverflow) = sec.multipliedReportingOverflow(by: 1_000)
        if mulOverflow { return UInt64.max }
        let (total, addOverflow) = secMs.addingReportingOverflow(msFromAtto)
        return addOverflow ? UInt64.max : total
    }

    func refreshNetworkDegraded() {
        degradedExpiryWorkItem?.cancel()
        degradedExpiryWorkItem = nil
        guard phase == .online, mode == .fixedNode, !NodeWizard.needsBinding(self) else {
            xrayNetworkDegraded = false
            resetGatewayHealthState(stopTimer: true)
            if networkDegraded { networkDegraded = false }
            return
        }
        let xrayRemaining = xray.degradedTimeRemaining
        xrayNetworkDegraded = xrayRemaining != nil
        let degraded = xrayNetworkDegraded || gatewayNetworkDegraded
        if networkDegraded != degraded { networkDegraded = degraded }
        if let xrayRemaining {
            let item = DispatchWorkItem { [weak self] in
                self?.refreshNetworkDegraded()
            }
            degradedExpiryWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + xrayRemaining + 0.05, execute: item)
        }
    }

    func clearNetworkDegraded() {
        degradedExpiryWorkItem?.cancel()
        degradedExpiryWorkItem = nil
        resetGatewayHealthState(stopTimer: true)
        xrayNetworkDegraded = false
        if networkDegraded { networkDegraded = false }
    }

    func markNodeReplaced() {
        noticeState = .init()
        nodeReplacementGeneration &+= 1
        dismissedDegradedBannerGeneration = nil
        clearSocksAuthRejectionStreak()
        xray.resetDegradedWindow()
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

    // MARK: host network changes

    var hasLiveFixedNetwork: Bool {
        (vmState == .starting || vmState == .running) && mode == .fixedNode && bootedMode == .fixedNode
    }

    #if DEBUG
    /// Tests drive the network entries against a real gateway without booting a VM.
    func attachGatewayForTesting(_ gateway: Gateway) { self.gateway = gateway }
    #endif

    func publishHostRevocation() {
        hostRevocation.publish(armed: hasLiveFixedNetwork && !admissionClosed, gateway: gateway)
    }

    /// Revoke the old authorization before waiting for the gateway to discard its flows. The watcher
    /// queue normally revoked through `hostRevocation` already; then only the account state is settled.
    func hostNetworkInvalidated(_ signature: NetworkChangeFilter.Signature,
                                reason: HostOutageReason = .network) {
        guard hasLiveFixedNetwork else { return }
        clearPendingAcceptedIP()
        clearInitialConnect()
        clearSocksAuthRejectionStreak()
        let alreadyRevoked = pendingHostPath != nil
        pendingHostPath = signature
        // Time waiting for the Mac to come online is not time spent retrying a node.
        defer { if !signature.satisfied { noticeState.deadline = nil } }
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
            networkError = nil
        }
        networkLog.record(reason == .sleep ? .hostSleepGated : .hostNetworkInvalidated)
        upstream = nil
        pauseNetwork(revokeGate: false, pauseGateway: !revokedOffMain)
        if reason == .sleep && !holdForUser { noticeState = .init() }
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

    // MARK: network (zero direct)

    func makeGateway(for instance: UUID) throws -> Gateway {
        let revocation = hostRevocation
        return try Gateway(callbackQueue: gatewayQueue, onFlushFailure: { [weak self] in
            revocation.gatewayPaused(vm: instance)
            revocation.markFlushFailed(vm: instance)
            DispatchQueue.main.async { [weak self] in self?.recordGatewayFlushFailure(for: instance) }
        }, onStateChange: { [weak self] state, epoch, pauseReason in
            if state == .pausedDisconnected { revocation.gatewayPaused(vm: instance, epoch: epoch) }
            DispatchQueue.main.async { [weak self] in
                self?.gatewayStateChanged(state, epoch: epoch, pauseReason: pauseReason, instance: instance)
            }
        })
    }

    func recordGatewayFlushFailure(for instance: UUID?) {
        // This failure belongs to the VM's sole NIC, even if its arming or host path changed.
        guard let instance, instance == readyVM, vmState == .starting || vmState == .running,
              !gatewayFlushFailed else { return }
        gatewayFlushFailed = true
        hostOutageReason = .network
        clearInitialConnect()
        pendingConnectProbe = nil
        clearPendingAcceptedIP()
        clearPendingExitConfirmation()
        clearSocksAuthRejectionStreak()
        netGate.close()
        bindingRetry = nil
        upstream = nil
        pauseNetwork(pauseGateway: false)
        reconnecting = false
        networkLog.record(.gatewayPaused)
        networkError = Self.gatewayFlushFailure
    }

    func gatewayStateChanged(_ state: Gateway.State, epoch: UInt64,
                             pauseReason: Gateway.PauseReason = .none, instance: UUID) {
        guard instance == readyVM, netGate.acceptsTraffic, pendingHostPath == nil else { return }
        handle(arming.callback(state, epoch: epoch, pauseReason: pauseReason))
    }

    func gatewayDidArm(_ epoch: UInt64, generation: Int, instance: UUID? = nil) {
        guard instance.map({ $0 == readyVM }) ?? (readyVM != nil),
              netGeneration == generation, netGate.acceptsTraffic, pendingHostPath == nil else { return }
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
            if gateway?.hasFlushFailed == true || hostRevocation.isFlushFailed(for: readyVM) {
                pendingConnectProbe = nil
                clearInitialConnect()
                return
            }
            guard let vmID = readyVM,
                  arming.armedEpoch != nil,
                  let generation = armedGeneration,
                  generation == netGeneration,
                  netGate.forwardingIsCurrent(generation),
                  !gatewayFlushFailed,
                  pendingHostPath == nil else {
                return
            }
            let now = currentMonotonicNow()
            if let attempt = initialConnectAttempt,
               attempt.vmID == vmID,
               attempt.generation == generation,
               now >= attempt.deadline {
                handleInitialConnectTimeout(vmID: vmID, requestToken: attempt.requestToken,
                                            generation: generation, now: now)
                return
            }
            let pendingProbe = takePendingConnectProbe(for: generation)
            clearInitialConnect(matchingGeneration: generation)
            clearPendingAcceptedIP()
            clearPendingExitConfirmation()
            clearSocksAuthRejectionStreak()
            if let pendingProbe {
                recordProbe(pendingProbe.result, checkedAt: pendingProbe.sampledAt)
            }
            if !netConnected {
                xray.resetDegradedWindow()
                resetGatewayHealthState(stopTimer: true)
                netConnected = true
                networkLog.record(.connected)
            } else {
                reconcileGatewayHealthPolling()
            }
            plugins.networkChanged(generation: generation)
            reconnecting = false
            hostOutageReason = nil
            networkError = nil
            startReconnectStabilityCheck()
        case .failed:
            guard vmState == .running || vmState == .starting else { return }
            pendingConnectProbe = nil
            clearInitialConnect()
            clearSocksAuthRejectionStreak()
            if hostOutageReason == .sleep { hostOutageReason = .network }
            networkLog.record(.gatewayPaused)
            plugins.networkChanged(generation: nil)
            netConnected = false
            networkError = Self.gatewayProbeFailure
            scheduleReconnect(reason: Self.gatewayProbeFailure)
        case .failedDnsHijack:
            guard vmState == .running || vmState == .starting else { return }
            pendingConnectProbe = nil
            clearInitialConnect()
            clearPendingAcceptedIP()
            clearPendingExitConfirmation()
            clearSocksAuthRejectionStreak()
            if hostOutageReason == .sleep { hostOutageReason = .network }
            networkLog.record(.gatewayPaused)
            plugins.networkChanged(generation: nil)
            netConnected = false
            holdForUser = true
            reconnecting = false
            networkError = Self.gatewayDnsHijackFailure
            noticeState.problem = .dns
            pauseNetwork()
        case .failedProxyAuth:
            guard vmState == .running || vmState == .starting else { return }
            pendingConnectProbe = nil
            clearInitialConnect()
            clearPendingAcceptedIP()
            clearPendingExitConfirmation()
            clearSocksAuthRejectionStreak()
            if hostOutageReason == .sleep { hostOutageReason = .network }
            networkLog.record(.gatewayPaused)
            plugins.networkChanged(generation: nil)
            netConnected = false
            holdForUser = true
            reconnecting = false
            networkError = Self.gatewayProxyAuthFailure
            noticeState.problem = .authentication
            pauseNetwork()
        }
    }

    static let gatewayProbeFailure = "经代理的连接检查未通过（超时或无响应，可能是代理延迟过高或已断开），已暂停联网并自动重试。"
    static let gatewayFlushFailure = "网络连接未能及时重置，已暂停联网。请关机后重新启动环境。"
    static let gatewayDnsHijackFailure = "网址解析被改写（fake-ip），已暂停联网。若连接的是本机 Clash / Surge 等软件端口，请关闭其 fake-ip，或更换远程网络后点「重试」。"
    static let gatewayProxyAuthFailure = "代理用户名或密码被拒绝，已暂停联网。请核对节点凭据后点「重试」。"
    static let socksAuthRejectedRetryingFailure = "代理拒绝了用户名或密码，正在自动重试。"
    static let socksAuthRejectedHoldFailure = "代理连续两次拒绝用户名或密码，已暂停联网。请核对节点凭据或稍后点「重试」。"
    static let initialConnectTimeoutFailure = "连接耗时过长，仍在自动重试。"
    nonisolated static let defaultInitialConnectTimeout: Duration = .seconds(60)
    nonisolated static let defaultXrayDiagnosticsDrainDelay: TimeInterval = 0.15

    private var effectiveInitialConnectTimeout: Duration {
        #if DEBUG
        if let override = initialConnectTimeoutForTesting { return override }
        #endif
        return Self.defaultInitialConnectTimeout
    }

    func currentMonotonicNow() -> ContinuousClock.Instant {
        #if DEBUG
        if let override = monotonicNowForTesting { return override() }
        #endif
        return .now
    }

    func clearInitialConnect(matchingGeneration generation: Int? = nil) {
        if let generation, let current = initialConnectAttempt, current.generation != generation {
            return
        }
        initialConnectWatchdog?.cancel()
        initialConnectWatchdog = nil
        if initialConnectAttempt != nil {
            initialConnectAttempt = nil
        }
    }

    private func beginInitialConnectWatchdog(vmID: UUID, generation: Int) {
        clearInitialConnect()
        let token = UUID()
        let deadline = currentMonotonicNow() + effectiveInitialConnectTimeout
        initialConnectAttempt = InitialConnectAttempt(
            vmID: vmID,
            requestToken: token,
            generation: generation,
            deadline: deadline
        )
        initialConnectWatchdog = Task { @MainActor [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.handleInitialConnectTimeout(vmID: vmID, requestToken: token,
                                             generation: generation, now: self.currentMonotonicNow())
        }
    }

    func handleInitialConnectTimeout(vmID: UUID, requestToken: UUID, generation: Int,
                                     now: ContinuousClock.Instant = .now) {
        guard let attempt = initialConnectAttempt,
              attempt.vmID == vmID,
              attempt.requestToken == requestToken,
              attempt.generation == generation,
              now >= attempt.deadline,
              readyVM == vmID,
              !netConnected,
              hasLiveFixedNetwork,
              pendingHostPath == nil,
              !holdForUser,
              !gatewayFlushFailed,
              !hostRevocation.isFlushFailed(for: vmID),
              gateway?.hasFlushFailed != true else {
            return
        }
        // Atomically compete with off-main revocations (HostRevocationHandle / xray exit).
        // Returning nil means a revoker already advanced or closed the gate: exit without backoff.
        guard netGate.advance(ifCurrent: generation) != nil else {
            clearInitialConnect(matchingGeneration: generation)
            return
        }
        clearInitialConnect(matchingGeneration: generation)
        clearSocksAuthRejectionStreak()
        if hostOutageReason == .sleep { hostOutageReason = .network }
        networkError = Self.initialConnectTimeoutFailure
        scheduleReconnect(reason: Self.initialConnectTimeoutFailure, revokeGate: false)
    }

    func clearPendingAcceptedIP() {
        pendingAcceptedIP = nil
    }

    func clearPendingExitConfirmation() {
        pendingExitConfirmation = nil
    }

    func clearSocksAuthRejectionStreak() {
        lastSocksAuthRejection = nil
    }

    private func isExitIPAccepted(_ ip: String, hostEpoch: UInt64) -> Bool {
        guard let grant = pendingAcceptedIP,
              let vmID = readyVM,
              grant.vmID == vmID,
              grant.nodeBindingGeneration == nodeReplacementGeneration,
              grant.hostPathEpoch == hostEpoch else {
            return false
        }
        return grant.exactIP == ip
    }

    private func takePendingConnectProbe(for generation: Int) -> PendingConnectProbe? {
        guard let pending = pendingConnectProbe, pending.generation == generation else { return nil }
        pendingConnectProbe = nil
        return pending
    }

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

    func cancelReconnectStability() {
        stabilityCheck?.cancel()
        stabilityCheck = nil
        reconnectBackoff.cancelStability()
    }

    func resetReconnectBackoff() {
        cancelReconnectStability()
        reconnectBackoff = ReconnectBackoff()
        retryCount = 0
    }

    func requireExitConfirmation(expected: String, observed: String) {
        clearInitialConnect()
        clearPendingAcceptedIP()
        clearSocksAuthRejectionStreak()
        pendingExitConfirmation = readyVM.map {
            PendingExitConfirmation(vmID: $0, nodeBindingGeneration: nodeReplacementGeneration, observedIP: observed)
        }
        noticeState.problem = .changed(expected, observed)
        networkLog.record(.exitIPChanged)
        hostOutageReason = nil
        networkError = "出口 IP 已变化（\(expected) → \(observed)），\(AccountPhase.pausedDisconnected.label)。确认无误后点「确认并重连」。"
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
        clearInitialConnect()
        clearPendingAcceptedIP()
        clearPendingExitConfirmation()
        clearSocksAuthRejectionStreak()
        hostOutageReason = nil
        holdForUser = true
        noticeState.problem = .flagged(ip, reason.shortLabel)
        networkError = "出口 IP（\(ip)）已标记为「\(reason.shortLabel)」，\(AccountPhase.pausedDisconnected.label)。请更换网络，或确认风险后点「仍要重连」。"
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

    private var resolvedXrayDiagnosticsDrainDelay: TimeInterval {
        #if DEBUG
        if let override = xrayDiagnosticsDrainDelayForTesting { return max(0, override) }
        #endif
        return Self.defaultXrayDiagnosticsDrainDelay
    }

    private nonisolated static func waitForXrayDiagnosticsDrain(
        delay: TimeInterval,
        token: ProxyProbe.Cancellation,
        gate: NetGate,
        generation: Int,
        session: XraySupervisor.LaunchSession
    ) -> Bool {
        guard !token.isCancelled, gate.current == generation, session.isCurrent() else { return false }
        let delayMs = max(0, Int((delay * 1000).rounded(.up)))
        guard delayMs > 0 else { return true }
        let deadline = ContinuousClock.now + .milliseconds(delayMs)
        while ContinuousClock.now < deadline {
            if token.isCancelled || gate.current != generation || !session.isCurrent() {
                return false
            }
            usleep(10_000)
        }
        return !token.isCancelled && gate.current == generation && session.isCurrent()
    }

    private func handleConfirmedSocksAccountRejection(
        vmID: UUID?,
        nodeBindingGeneration: UInt64,
        hostPathEpoch: UInt64,
        childSessionID: UUID
    ) {
        guard hasLiveFixedNetwork,
              let currentVM = readyVM,
              vmID == currentVM,
              nodeReplacementGeneration == nodeBindingGeneration,
              pendingHostPath == nil else {
            clearSocksAuthRejectionStreak()
            return
        }
        clearPendingAcceptedIP()
        clearPendingExitConfirmation()
        guard hostRevocation.currentHostEpoch == hostPathEpoch else {
            clearSocksAuthRejectionStreak()
            networkError = Self.socksAuthRejectedRetryingFailure
            scheduleReconnect(reason: Self.socksAuthRejectedRetryingFailure)
            return
        }
        if let previous = lastSocksAuthRejection,
           previous.vmID == currentVM,
           previous.nodeReplacementGeneration == nodeBindingGeneration,
           previous.hostPathEpoch == hostPathEpoch {
            if previous.childSessionID == childSessionID {
                networkError = Self.socksAuthRejectedRetryingFailure
                scheduleReconnect(reason: Self.socksAuthRejectedRetryingFailure)
                return
            }
            clearSocksAuthRejectionStreak()
            networkError = Self.socksAuthRejectedHoldFailure
            noticeState.problem = .authentication
            holdForUser = true
            reconnecting = false
            pauseNetwork()
            return
        }
        lastSocksAuthRejection = ConsecutiveSocksAuthRejection(
            vmID: currentVM,
            nodeReplacementGeneration: nodeBindingGeneration,
            hostPathEpoch: hostPathEpoch,
            childSessionID: childSessionID
        )
        networkError = Self.socksAuthRejectedRetryingFailure
        scheduleReconnect(reason: Self.socksAuthRejectedRetryingFailure)
    }

    /// Immediately revokes all guest flows without blocking the main actor on gateway FFI.
    /// Never routes elsewhere.
    func pauseNetwork(revokeGate: Bool = true, pauseGateway: Bool = true) {
        if revokeGate && netGate.acceptsTraffic { _ = netGate.advance() }
        plugins.networkChanged(generation: nil)
        armedGeneration = nil
        arming.reset()
        cancelReconnectStability()
        netConnected = false
        xray.resetDegradedWindow()
        clearNetworkDegraded()
        cancelAllProbes()
        clearRecheck()
        pendingConnectProbe = nil
        clearInitialConnect()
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
    /// `initialIntent` is true only for one-shot initial boot or fresh hot-bind connections (#516).
    func connectNetwork(secret: ProxySecret, userInitiated: Bool, hostEpoch: UInt64? = nil, initialIntent: Bool = false) {
        guard netGate.acceptsTraffic, hasLiveFixedNetwork, pendingHostPath == nil, let gw = gateway else {
            if hostOutageReason == .sleep && pendingHostPath == nil { hostOutageReason = nil }
            return
        }
        let authorization = hostRevocation.beginConnect(expectedHostEpoch: hostEpoch)
        guard case .granted(let gen, let admittedEpoch) = authorization else {
            clearInitialConnect()
            clearPendingAcceptedIP()
            if case .hostPathUnusable = authorization {
                // E.g. a boot while the Mac is offline: the watcher's restoration and recovery resume it.
                pendingHostPath = NetworkChangeFilter.Signature(satisfied: false, interfaces: [])
                if hostOutageReason == .sleep { hostOutageReason = .network }
            }
            return
        }
        hasNetworkActivity = true
        cancelAllProbes()
        pendingConnectProbe = nil
        clearInitialConnect()
        let gate = netGate
        let revocation = hostRevocation
        let commands = gatewayQueue
        let probes = probeQueue
        let tracker = probeTracker
        let x = xray
        let vmID = readyVM
        let bindingGen = nodeReplacementGeneration
        let isSingleHopSOCKS5 = secret.isSingleHopSOCKS5
        let helper = resolvedProbeHelper
        let sigkillGrace = resolvedProbeSigkillGrace
        let drainDelay = resolvedXrayDiagnosticsDrainDelay
        #if DEBUG
        let startUpstream = startUpstreamForTesting
        let startUpstreamSession = startUpstreamSessionForTesting
        let onSetProxy = onGatewaySetProxyForTesting
        #endif
        if noticeState.problem != nil || initialIntent { noticeState = .init() }
        if hostOutageReason != .sleep { noticeState.begin(at: currentMonotonicNow()) }
        noticeState.manualGeneration = userInitiated ? gen : nil
        if initialIntent, let vmID {
            beginInitialConnectWatchdog(vmID: vmID, generation: gen)
        }
        reconnecting = true
        if userInitiated {
            holdForUser = false
            clearSocksAuthRejectionStreak()
        }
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
                    self.clearSocksAuthRejectionStreak()
                    if self.hostOutageReason == .sleep { self.hostOutageReason = .network }
                    self.networkLog.record(.xrayExited)
                    self.netConnected = false
                    self.scheduleReconnect(reason: "xray 退出（\(code)）")
                }
            }
        }
        let finishConnect: @Sendable (Result<(UpstreamEndpoint, ProxyProbe.Result), Error>, (kind: NodeCheckReport.RuntimeRefinementKind, sessionID: UUID)?) -> Void = { [weak self] outcome, refinedAuth in
            DispatchQueue.main.async {
                guard let self, self.netGeneration == gen else { return }
                switch outcome {
                case .failure(is CancellationError):
                    self.noticeState.manualGeneration = nil
                    self.pendingConnectProbe = nil
                    self.clearInitialConnect(matchingGeneration: gen)
                    return
                case .failure(let e):
                    self.pendingConnectProbe = nil
                    self.clearInitialConnect(matchingGeneration: gen)
                    if self.hostOutageReason == .sleep { self.hostOutageReason = .network }
                    self.networkLog.record(.connectProbeFailed)
                    if let refinedAuth, refinedAuth.kind == .socksAccountRejected {
                        self.handleConfirmedSocksAccountRejection(
                            vmID: vmID,
                            nodeBindingGeneration: bindingGen,
                            hostPathEpoch: admittedEpoch,
                            childSessionID: refinedAuth.sessionID
                        )
                        return
                    }
                    self.clearSocksAuthRejectionStreak()
                    self.networkError = "\(e)"
                    if let pe = e as? ProxyProbe.ProbeError, pe.needsUserAction {
                        // Retrying the same node cannot fix this (e.g. fake-ip DNS, native proxyAuth,
                        // unsupported SOCKS auth method); wait for the user.
                        self.clearPendingAcceptedIP()
                        self.clearPendingExitConfirmation()
                        self.noticeState.problem = refinedAuth?.kind == .socksAuthMethodUnsupported ? .settings : .problem(for: pe)
                        self.holdForUser = true
                        self.reconnecting = false
                        self.pauseNetwork()
                        return
                    }
                    self.scheduleReconnect(reason: "\(e)")
                case .success(let (ep, probe)):
                    self.clearSocksAuthRejectionStreak()
                    if let expectedIP, expectedIP != probe.ip, !self.isExitIPAccepted(probe.ip, hostEpoch: admittedEpoch) {
                        self.requireExitConfirmation(expected: expectedIP, observed: probe.ip)
                        return
                    }
                    self.pendingConnectProbe = PendingConnectProbe(generation: gen, result: probe, sampledAt: Date())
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
                                self.gatewayDidArm(epoch, generation: gen, instance: vmID)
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
                                self.pendingConnectProbe = nil
                                self.clearInitialConnect(matchingGeneration: gen)
                                self.clearSocksAuthRejectionStreak()
                                if self.hostOutageReason == .sleep { self.hostOutageReason = .network }
                                self.networkLog.record(.connectSetProxyFailed)
                                let formatted = UserErrorFormatter.message(error)
                                self.networkError = formatted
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
            let launchSession: XraySupervisor.LaunchSession?
            do {
                #if DEBUG
                if let startUpstreamSession {
                    let started = try startUpstreamSession(secret, onUnexpectedExit)
                    ep = started.endpoint
                    launchSession = started
                } else if let startUpstream {
                    ep = try startUpstream(secret, onUnexpectedExit)
                    launchSession = nil
                } else {
                    let started = try x.startSession(secret: secret, onUnexpectedExit: onUnexpectedExit)
                    ep = started.endpoint
                    launchSession = started
                }
                #else
                let started = try x.startSession(secret: secret, onUnexpectedExit: onUnexpectedExit)
                ep = started.endpoint
                launchSession = started
                #endif
            } catch {
                finishConnect(.failure(error), nil)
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
                do {
                    // Probe the exit (HTTPS via nethelper) and the gateway's DNS path through the same
                    // upstream before any guest traffic flows.
                    let probe = try ProxyProbe(proxy: ep.probeEndpoint).run(helper: helper, cancellation: token)
                    if token.isCancelled || gate.current != gen { return }
                    finishConnect(.success((ep, probe)), nil)
                } catch {
                    if token.isCancelled || gate.current != gen { return }
                    var finalError: Error = error
                    var refinedAuth: (kind: NodeCheckReport.RuntimeRefinementKind, sessionID: UUID)? = nil
                    if isSingleHopSOCKS5,
                       let launchSession,
                       NodeCheckReport.canRefineForRuntimeSocks(error) {
                        guard Self.waitForXrayDiagnosticsDrain(
                            delay: drainDelay,
                            token: token,
                            gate: gate,
                            generation: gen,
                            session: launchSession
                        ) else {
                            return
                        }
                        let snap = launchSession.diagnostics.snapshot
                        guard !token.isCancelled, gate.current == gen, launchSession.isCurrent() else { return }
                        let refined = NodeCheckReport.refineForRuntime(
                            error,
                            xrayFailures: snap.failures,
                            strongEvidence: snap.strongEvidence
                        )
                        finalError = refined.error
                        if refined.kind == .socksAccountRejected || refined.kind == .socksAuthMethodUnsupported {
                            refinedAuth = (refined.kind, snap.sessionID)
                        }
                    }
                    if token.isCancelled || gate.current != gen { return }
                    finishConnect(.failure(finalError), refinedAuth)
                }
            }
        }
    }

    private func scheduleReconnect(reason: String, revokeGate: Bool = true) {
        clearInitialConnect()
        guard netGate.acceptsTraffic, hasLiveFixedNetwork, pendingHostPath == nil, !holdForUser else { return }
        pauseNetwork(revokeGate: revokeGate)
        guard !gatewayFlushFailed, !hostRevocation.isFlushFailed(for: readyVM), gateway?.hasFlushFailed != true else { return }
        noticeState.begin(at: currentMonotonicNow())
        noticeState.manualGeneration = nil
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
        // Coalesce/ignore redundant manual retries while a zero-failure initial connect is still in flight.
        if userInitiated, isInitialConnectActive, reconnectBackoff.attempts == 0,
           !holdForUser, !gatewayFlushFailed, pendingHostPath == nil, bindingRetry == nil {
            return
        }
        let hostEpoch = hostRevocation.currentHostEpoch
        let confirmedExit = userInitiated ? pendingExitConfirmation : nil
        guard let secret = networkRetrySecret(userInitiated: userInitiated) else { return }
        if userInitiated {
            if let confirmed = confirmedExit,
               let vmID = readyVM,
               confirmed.vmID == vmID,
               confirmed.nodeBindingGeneration == nodeReplacementGeneration {
                pendingAcceptedIP = PendingAcceptedIP(
                    vmID: vmID,
                    nodeBindingGeneration: nodeReplacementGeneration,
                    hostPathEpoch: hostEpoch,
                    exactIP: confirmed.observedIP
                )
            }
            clearPendingExitConfirmation()
            clearSocksAuthRejectionStreak()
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
                noticeState.retryRefusal = message
                if holdForUser, let networkError {
                    if !networkError.hasSuffix(message) { self.networkError = "\(networkError) \(message)" }
                } else {
                    networkError = message
                }
                return nil
            }
        }
        guard userInitiated || !holdForUser else { return nil }
        // A failed attempt to read the node must not turn explicit exit consent into a generic retry.
        guard !store.bindingPending(id) else {
            if userInitiated { noticeState.retryRefusal = "网络更换尚未完成，请稍后重试。" }
            if !holdForUser { noticeState.problem = .settings }
            pauseNetwork()
            return nil
        }
        let secret: ProxySecret
        if netGate.acceptsTraffic {
            guard let active = try? store.secrets.load(id) else {
                if userInitiated { noticeState.retryRefusal = "没有找到网络信息，请重新设置网络。" }
                if !holdForUser { noticeState.problem = .settings }
                networkError = "没有找到该环境的代理信息（\(store.secrets.kind.label)）"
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
            let hadNetworkFailure = reconnectBackoff.attempts > 0 || holdForUser
            if hadNetworkFailure {
                _ = reconnectBackoff.failed()
                retryCount = reconnectBackoff.attempts
            }
            holdForUser = false
        }
        return secret
    }

    /// Background exit-IP check cadence (15 min). Live loss revocation is handled on demand by
    /// the Rust gateway, so this timer only guards against silent exit-IP drift without hammering
    /// third-party IP lookup APIs.
    nonisolated static let periodicRecheckInterval: TimeInterval = 900

    func recordProbe(_ p: ProxyProbe.Result, checkedAt: Date = Date()) {
        guard !admissionClosed else { return }
        let persistedForSameIP = config.lastProbe?.ip == p.ip ? config.lastProbe?.timezone : nil
        let effectiveTimezone = GeoTimeZone.validated(p.timezone) ?? persistedForSameIP
        let next = AccountConfig.Probe(
            ip: p.ip,
            location: p.location,
            isp: p.isp,
            latencyMs: p.latencyMs,
            checkedAt: checkedAt,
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
                    completion?(self.networkError)
                case .holdForUser(let reason):
                    self.clearPendingAcceptedIP()
                    self.clearPendingExitConfirmation()
                    self.clearSocksAuthRejectionStreak()
                    self.networkLog.record(.recheckNeedsAction)
                    if case .failure(let error) = r { self.noticeState.problem = .problem(for: error) }
                    self.networkError = "检测失败：\(reason)"
                    self.holdForUser = true
                    self.reconnecting = false
                    self.pauseNetwork()
                    completion?(self.networkError)
                case .reconnect(let reason):
                    self.clearSocksAuthRejectionStreak()
                    switch trigger {
                    case .manual: self.networkLog.record(.manualRecheckFailed)
                    case .periodic: self.networkLog.record(.periodicRecheckFailed)
                    }
                    self.networkError = "检测失败：\(reason)"
                    self.scheduleReconnect(reason: reason)
                    completion?(self.networkError)
                case .ignoreTransientFailure:
                    self.networkLog.record(.periodicRecheckFailed)
                    completion?(nil)
                }
            }
        }
    }

    func clearRecheck() {
        recheckRequest = nil
        if let id = recheckProbeID {
            recheckProbeID = nil
            probeTracker.cancel(id)
        }
        if checking { checking = false }
    }
}

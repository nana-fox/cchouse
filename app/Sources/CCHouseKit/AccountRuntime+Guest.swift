import AppKit
import CCHCore
import Foundation

// Guest session engine: guestd connection wiring, ping and startup confirmation, clock, timezone,
// display and appearance sync, Claude login status, clipboard waiters and the display view. Replies
// are applied only while the VM that sent the request is still the live one.

extension AccountRuntime {
    func applyIMEState(_ state: GuestIMEState) {
        imeState = state
        vmView?.updateGuestIMEState(state)
    }

    func wireGuestReady(for readyVM: UUID) {
        let epoch = pingEpoch
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            self?.claudeHandshakeDeadline(for: readyVM, epoch: epoch)
        }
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
            self.guestSpace = GuestSpace(vm: readyVM, freeBytes: nil, low: false)
            self.resetClaudeQuery()
            self.claudeStatusError = "环境连接已断开，等待重连"
            self.lastSyncedGuestTimeZone = nil
            self.geoSyncGeneration &+= 1
            self.confirmedDisplayScale = nil
            self.displayScaleGeneration &+= 1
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
            self.resetClaudeQuery()
            self.shareFence.awaitingPing()
            self.syncGuestClock()
            self.syncGuestGeo(force: true)
            self.syncDisplayScale()
            self.vmView?.scheduleDisplayCheck()
            self.sendColorScheme()
            self.pingGuest(for: readyVM, epoch: self.pingEpoch)
        }
    }

    func claudeHandshakeDeadline(for instance: UUID, epoch: UUID) {
        guard acceptsReadyVM(instance), pingEpoch == epoch, case .awaitingPing = claudeQuery,
              claudeStatusError == nil else { return }
        claudeStatusError = "暂时无法连接环境，正在重试"
    }

    private func pingGuest(for instance: UUID, epoch: UUID) {
        guard acceptsReadyVM(instance), pingEpoch == epoch, guest.isConnected else { return }
        guest.send(.ping, timeout: 3) { [weak self] result in
            guard let self, self.pingEpoch == epoch, self.guest.isConnected else { return }
            if case .success(let body) = result {
                self.confirmGuestPing(for: instance, body: body)
            } else {
                if self.acceptsReadyVM(instance), case .awaitingPing = self.claudeQuery {
                    self.claudeStatusError = "暂时无法确认环境版本，正在重试"
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.pingGuest(for: instance, epoch: epoch)
                }
            }
        }
    }

    func confirmGuestPing(for instance: UUID, body: GuestChannel.Body) {
        guard acceptsReadyVM(instance) else { return }
        if guest.isConnected, case .awaitingPing = claudeQuery {
            claudeStatusError = nil
            if ClaudeStatus.supportsIdentity(body) {
                claudeQuery = .idle
                refreshClaudeStatus()
            } else {
                claudeQuery = .unsupported
                claudeStatusError = "此环境版本无法核验登录状态，可在终端查看"
            }
        }
        guestBuild = body["build"]?.string
        browserPoweroffGeneration = body["chromium_prepare_poweroff"]?.bool == true ? guest.connectionGeneration : nil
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
            if !guiReady { vmView?.scheduleDisplayCheck() }
            guiReady = true
            bootText = nil
        }
        guard guestStartup != .ready else { return }
        guestStartup = .ready
        // Backups and restores sweep for themselves. This covers leftovers no later backup would reach.
        if operation == nil, vm != nil {
            Task { await AccountBackupCoordinator.sweepGuestLeftovers(self) }
        }
        flushStartWaiters(for: instance, .success(()))
    }

    static func acceptsReadyVM(_ readyVM: UUID, current: UUID?, state: VMState) -> Bool {
        current == readyVM && state == .running
    }

    func acceptsReadyVM(_ readyVM: UUID) -> Bool {
        Self.acceptsReadyVM(readyVM, current: self.readyVM, state: vmState)
    }

    /// Sets the guest clock to the host's (after guestd connects and after the Mac wakes: a VM that
    /// slept with it keeps the old time, breaking TLS / OAuth). Older guestd ignores the op.
    func syncGuestClock() {
        guard vmState == .running || vmState == .starting else { return }
        guest.send(.syncTime(unixSecs: Int(Date().timeIntervalSince1970)))
    }

    func cancelWakeClockSync() {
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
        if let vmView, vmView.window != nil {
            vmView.scheduleDisplayCheck()
        } else {
            syncDisplayScale()
        }
    }

    // MARK: display scale (1x / 2x)

    /// Window moved to another screen / the screen's scale changed (GuestDisplayView).
    func screenChanged(_ screen: NSScreen?) {
        displayScale = DisplayMetrics.scale(of: screen)
        if confirmedDisplayScale != displayScale { syncDisplayScale() }
    }

    /// A scale acknowledgement belongs to one connection and one target. Even an unchanged
    /// scale is replayed after a display transition so the guest can verify its X11 mode.
    func syncDisplayScale(attempt: Int = 0) {
        guard guest.isConnected, vmState == .running else { return }
        if let screen = vmView?.window?.screen { displayScale = DisplayMetrics.scale(of: screen) }
        let scale = displayScale
        confirmedDisplayScale = nil
        displayScaleGeneration &+= 1
        let generation = displayScaleGeneration
        guest.send(.displayScale(scale), timeout: 4) { [weak self] result in
            guard let self, self.displayScaleGeneration == generation,
                  self.guest.isConnected, self.vmState == .running else { return }
            if case .success = result {
                self.confirmedDisplayScale = scale
                return
            }
            let delays = [0.25, 1.0, 3.0]
            guard attempt < delays.count else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
                guard let self, self.displayScaleGeneration == generation else { return }
                self.syncDisplayScale(attempt: attempt + 1)
            }
        }
    }

    // MARK: color scheme (#288)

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

    private static let claudeAttemptLimit = 8

    static func claudeStatusErrorMessage(attempt: Int, error: Error) -> String? {
        if attempt >= claudeAttemptLimit {
            return "暂时无法读取登录状态，请切换页面重试或重启环境"
        }
        if attempt >= 4 {
            let reason = UserErrorFormatter.summary(error)
            return "暂时无法读取登录状态（\(reason)），稍后自动重试"
        }
        return nil
    }

    func resetClaudeQuery() {
        claudeQuery = .awaitingPing
        claudeRetry = 0
        if claude?.loggedIn == true { usageBoundary = Date() }
        claude = nil
        claudeStatusError = nil
    }

    /// All triggers share one request and at most one follow-up. A disconnected
    /// channel fails pending requests before notifying its owner, so the epoch
    /// alone cannot fence their callbacks.
    func refreshClaudeStatus() {
        #if DEBUG
        if isUIPreviewAccount { return }
        #endif
        guard let instance = readyVM, acceptsReadyVM(instance), guest.isConnected,
              mode != .offline, lifecycleRefusal == nil else { return }
        switch claudeQuery {
        case .awaitingPing, .unsupported: return
        case .loading(let id, _):
            claudeQuery = .loading(id, again: true)
            return
        case .idle, .retry: break
        }
        let epoch = pingEpoch, ticket = UUID()
        claudeQuery = .loading(ticket, again: false)
        guest.send(.claudeStatus, timeout: 8) { [weak self] result in
            guard let self, self.acceptsReadyVM(instance), self.guest.isConnected,
                  self.pingEpoch == epoch, case .loading(let current, let again) = self.claudeQuery,
                  current == ticket else { return }
            self.claudeQuery = .idle
            guard self.mode != .offline, self.lifecycleRefusal == nil else {
                if self.claude?.loggedIn == true { self.usageBoundary = Date() }
                self.claude = nil
                return
            }
            // A successful transport may still carry an unknown identity (e.g. CLI timeout).
            // Only a confirmed login or logout starts a fresh retry budget.
            let attempt = min(self.claudeRetry + 1, Self.claudeAttemptLimit)
            switch result {
            case .success(let body):
                var status = ClaudeStatus(body: body)
                if let previous = self.claude, previous.loggedIn,
                   !status.loggedIn || previous.email != status.email || previous.plan != status.plan {
                    self.usageBoundary = status.fetchedAt
                }
                if let boundary = self.usageBoundary { status.suppressUsage(since: boundary) }
                self.claude = status
                self.claudeStatusError = nil
                self.claudeRetry = status.login == nil ? attempt : 0
            case .failure(let error):
                if self.claude?.loggedIn == true { self.usageBoundary = Date() }
                self.claude = nil
                self.claudeRetry = attempt
                self.claudeStatusError = Self.claudeStatusErrorMessage(attempt: attempt, error: error)
                    ?? "暂时无法读取登录状态，稍后自动重试"
            }
            if again {
                self.refreshClaudeStatus()
            } else if (1..<Self.claudeAttemptLimit).contains(self.claudeRetry) {
                self.claudeQuery = .retry(ticket)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    self?.retryIfCurrent(instance: instance, epoch: epoch, ticket: ticket)
                }
            }
        }
    }

    /// One reading of the environment's own disk, valid only for the VM it came from.
    struct GuestSpace: Equatable {
        static let warningEnterBytes: UInt64 = 2 << 30
        static let warningExitBytes: UInt64 = 5 << 29
        let vm: UUID
        let freeBytes: UInt64?
        let low: Bool
    }

    /// Never starts the environment, and leaves it alone while it is connecting or an operation owns it.
    func refreshGuestSpace() async {
        guard let vm = readyVM, acceptsReadyVM(vm), guest.isConnected,
              operation == nil, lifecycleRefusal == nil else { return }
        let epoch = pingEpoch
        let free = await desktopApps.guestFreeBytes()
        guard !Task.isCancelled, acceptsReadyVM(vm), pingEpoch == epoch, guest.isConnected,
              operation == nil, lifecycleRefusal == nil else { return }
        let wasLow = guestSpace?.vm == vm && guestSpace?.low == true
        let limit = wasLow ? GuestSpace.warningExitBytes : GuestSpace.warningEnterBytes
        let reading = GuestSpace(vm: vm, freeBytes: free, low: free.map { $0 < limit } ?? false)
        if reading != guestSpace { guestSpace = reading }
    }

    func retryIfCurrent(instance: UUID, epoch: UUID, ticket: UUID) {
        guard acceptsReadyVM(instance), guest.isConnected, pingEpoch == epoch,
              case .retry(let current) = claudeQuery, current == ticket else { return }
        refreshClaudeStatus()
    }

    var hasActiveTerminalSessions: Bool {
        vmState == .running && (terminal.isLive || externalSessions > 0)
    }

    // externalSessions also counts handshakes, pipes and SSH forwarding.
    func hasConnectedTerminal(in server: ControlServer?) -> Bool {
        vmState == .running && (terminal.isLive || server?.hasLivePTY(for: id) == true)
    }

    // MARK: browser view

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

/// Real pixels for the VZ scanout and the 1x / 2x scale handed to the guest.
enum DisplayMetrics {
    /// Unlike the boot size, a mounted view must use its actual pixels, even below the boot floor.
    static func repairSize(backing: CGSize, current: CGSize) -> CGSize? {
        let pixels = CGSize(width: backing.width.rounded(), height: backing.height.rounded())
        guard pixels.width > 0, pixels.height > 0, pixels != current else { return nil }
        return pixels
    }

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

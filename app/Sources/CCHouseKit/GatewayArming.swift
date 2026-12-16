import CCHGateway

/// Decides what a gateway state callback means for the current upstream (main actor, pure).
///
/// `Gateway` tags each callback with the arming epoch current when Rust emitted it, and
/// `setProxy` returns the epoch of the new arming. The Rust gateway reports PAUSED_DISCONNECTED
/// after *every* failed probe — including the first one after SetProxy — so for the armed epoch:
/// - `.connected` → up;
/// - `.pausedDisconnected` → this upstream failed (first probe or later loss): show it and back off.
/// Callbacks with any other epoch (our own pause / revoke, superseded armings) are ignored.
///
/// The arming epoch reaches the main actor via a separate hop from the net queue, so a fast first
/// failure can arrive *before* `armed(_:)`; it is remembered and reported by `armed(_:)` instead of
/// being dropped (which used to leave the UI on 「正在重试（第 1 次）」 forever).
struct GatewayArming: Equatable {
    enum Verdict: Equatable { case ignore, connected, failed, failedDnsHijack, failedProxyAuth }

    private(set) var armedEpoch: UInt64?
    /// Latest paused epoch seen while nothing (or something older) was armed.
    private var earlyFailure: UInt64?
    private var earlyFailureReason: Gateway.PauseReason = .none
    private var earlyConnected: UInt64?

    private static func failureVerdict(for reason: Gateway.PauseReason) -> Verdict {
        switch reason {
        case .dnsHijack: return .failedDnsHijack
        case .proxyAuth: return .failedProxyAuth
        case .none, .probeFailed: return .failed
        }
    }

    /// `setProxy` returned `epoch` for the current network generation.
    mutating func armed(_ epoch: UInt64) -> Verdict {
        armedEpoch = epoch
        let reason = earlyFailureReason
        defer { earlyFailure = nil; earlyFailureReason = .none; earlyConnected = nil }
        if earlyFailure == epoch {
            armedEpoch = nil
            return Self.failureVerdict(for: reason)
        }
        if earlyConnected == epoch { return .connected }
        return .ignore
    }

    mutating func callback(_ state: Gateway.State, epoch: UInt64, pauseReason: Gateway.PauseReason = .none) -> Verdict {
        guard let armed = armedEpoch, armed == epoch else {
            // Possibly the arming we are about to learn about; anything older is noise.
            if armedEpoch.map({ epoch > $0 }) ?? true {
                if state == .pausedDisconnected {
                    earlyFailure = epoch
                    earlyFailureReason = pauseReason
                } else {
                    earlyConnected = epoch
                }
            }
            return .ignore
        }
        switch state {
        case .connected: return .connected
        case .pausedDisconnected:
            armedEpoch = nil // report a failure once; the retry arms a new epoch
            return Self.failureVerdict(for: pauseReason)
        }
    }

    /// Pause / stop / new attempt: nothing is armed any more.
    mutating func reset() { self = GatewayArming() }
}

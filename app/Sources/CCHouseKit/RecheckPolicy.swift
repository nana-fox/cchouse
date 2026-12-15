import CCHCore

/// Whether an exit-IP / DNS recheck was triggered by the user clicking「检测」, the background timer,
/// or a same-network Mac sleep/wake recovery.
enum RecheckTrigger: Equatable, Sendable {
    case manual
    case periodic
    case wake
}

/// Pure decision for a live-upstream `ProxyProbe` recheck.
///
/// Zero-direct and exit-IP-pinning invariants hold for all triggers:
/// - A drifted exit IP always pauses and asks the user to confirm.
/// - `needsUserAction` (e.g. fake-IP DNS hijack or proxy auth rejection) always holds and pauses.
/// - Deterministic TLS/REALITY handshake failures (`.tlsHandshake`) always trigger reconnect even
///   on periodic checks instead of silently staying connected while new flows fail.
/// - A transient probe failure (e.g. third-party IP lookup rate-limit/timeout or high-latency jitter)
///   triggers reconnect on explicit manual checks and Mac wake checks (catching half-open/dead proxies
///   immediately instead of waiting up to 15 min); periodic checks leave live-loss revocation to the
///   Rust gateway's demand-driven health probes so healthy connections are never falsely cut.
enum RecheckDecision: Equatable {
    case record(ProxyProbe.Result)
    case confirmExitChange(expected: String, observed: String)
    case holdForUser(reason: String)
    case reconnect(reason: String)
    case ignoreTransientFailure
}

enum RecheckPolicy {
    static func decide(
        trigger: RecheckTrigger,
        expectedIP: String?,
        outcome: Result<ProxyProbe.Result, Error>
    ) -> RecheckDecision {
        switch outcome {
        case .success(let probe):
            if let expectedIP, expectedIP != probe.ip {
                return .confirmExitChange(expected: expectedIP, observed: probe.ip)
            }
            return .record(probe)
        case .failure(let error):
            if let pe = error as? ProxyProbe.ProbeError {
                if pe.needsUserAction {
                    return .holdForUser(reason: "\(error)")
                }
                if case .nethelper(let failure) = pe, failure.kind == .tlsHandshake {
                    return .reconnect(reason: "\(error)")
                }
            }
            switch trigger {
            case .periodic:
                return .ignoreTransientFailure
            case .manual, .wake:
                return .reconnect(reason: "\(error)")
            }
        }
    }
}

import CCHGateway
import Foundation

/// Single Swift pure-function weak-network evaluator over raw per-generation gateway confirmation
/// snapshots (zero slow/degraded thresholds in Rust).
///
/// Thresholds are calibrated against real `cch-gateway` production timings:
/// - `last_admit_ms` measures first-path admission (SOCKS5 connect + DNS A + DNS AAAA ≈ 3 RTT) and
///   is never overwritten by background backfill.
/// - Direct cold confirmations (`!hadWarm` or `trigger == .fastFail`) take ~2 RTT (< `last_admit_ms`
///   when healthy). Warm-fallback cold confirmations (`trigger == .stall && hadWarm`) additionally wait
///   up to `warm_head_start` (2500 ms) before hedging cold.
/// - `queue_wait_ms` (from the per-process 2/s `DialLimiter`) is always subtracted before comparison.
/// - `winner == .warm` (including warm winning after cold hedge) and `winner == .business` (business
///   liveness, not a probe timing) are explicitly excluded from slow-cold scoring.
struct GatewayWeakNetworkEvaluator {
    struct Thresholds: Equatable, Sendable {
        /// Sliding observation window anchored to `stats.nowMonotonicMs` (ms).
        let windowMs: UInt64
        /// Minimum net cold-proof duration (ms, after subtracting `queueWaitMs`) to count as slow.
        let directColdFloorMs: UInt64
        /// Upper cap on baseline-scaled direct cold threshold (`admitBaselineMultiplier * lastAdmitMs`).
        let directColdCeilingMs: UInt64
        /// Baseline multiplier applied to `lastAdmitMs`.
        let admitBaselineMultiplier: UInt64
        /// Extra allowance for warm-fallback cold rounds (`trigger == .stall && hadWarm`), matching
        /// `PRODUCTION.warm_head_start` (2500 ms).
        let warmHeadStartAllowanceMs: UInt64
        /// Upper cap on warm-fallback cold threshold (ms).
        let warmFallbackCeilingMs: UInt64
        /// Maximum `firstProofMs` for an unhedged warm confirmation to count as healthy recovery proof.
        let warmHealthyCeilingMs: UInt64
        /// Slow cold confirmations inside `windowMs` required to declare weak network.
        let slowColdTriggerCount: Int
        /// Consecutive healthy probe confirmations strictly after the latest slow sample required for
        /// active recovery before window expiry.
        let recoveryHealthyCount: Int

        static let production = Thresholds(
            windowMs: 180_000,
            directColdFloorMs: 4_500,
            directColdCeilingMs: 10_000,
            admitBaselineMultiplier: 2,
            warmHeadStartAllowanceMs: 2_500,
            warmFallbackCeilingMs: 12_500,
            warmHealthyCeilingMs: 2_500,
            slowColdTriggerCount: 3,
            recoveryHealthyCount: 2
        )
    }

    struct State: Equatable, Sendable {
        var generation: UInt64
        var isDegraded: Bool
        /// Per-generation evidence cutoff: samples with `seq <= recoveredAfterSeq` are ignored after
        /// active healthy recovery so old in-window events cannot immediately re-light amber on the next poll.
        var recoveredAfterSeq: UInt64
        var recoveredAtMonotonicMs: UInt64?

        init(generation: UInt64 = 0, isDegraded: Bool = false,
             recoveredAfterSeq: UInt64 = 0, recoveredAtMonotonicMs: UInt64? = nil) {
            self.generation = generation
            self.isDegraded = isDegraded
            self.recoveredAfterSeq = recoveredAfterSeq
            self.recoveredAtMonotonicMs = recoveredAtMonotonicMs
        }
    }

    struct Evaluation: Equatable, Sendable {
        let state: State
        let activeSlowColdCount: Int
        /// Milliseconds until enough slow samples slide out of `windowMs` to clear degradation (when degraded).
        let nextWindowExpiryMs: UInt64?
    }

    static func directColdThresholdMs(
        lastAdmitMs: UInt32,
        thresholds: Thresholds = .production
    ) -> UInt64 {
        let scaled = UInt64(lastAdmitMs).multipliedReportingOverflow(by: thresholds.admitBaselineMultiplier)
        let baseline = scaled.overflow ? thresholds.directColdCeilingMs : scaled.partialValue
        return min(thresholds.directColdCeilingMs, max(thresholds.directColdFloorMs, baseline))
    }

    static func warmFallbackColdThresholdMs(
        lastAdmitMs: UInt32,
        thresholds: Thresholds = .production
    ) -> UInt64 {
        let direct = directColdThresholdMs(lastAdmitMs: lastAdmitMs, thresholds: thresholds)
        return min(thresholds.warmFallbackCeilingMs, direct + thresholds.warmHeadStartAllowanceMs)
    }

    static func netProofMs(of sample: Gateway.ConfirmSample) -> UInt64 {
        let proof = UInt64(sample.firstProofMs)
        let queue = UInt64(sample.queueWaitMs)
        return proof > queue ? proof - queue : 0
    }

    static func isSlowColdSample(
        _ sample: Gateway.ConfirmSample,
        lastAdmitMs: UInt32,
        thresholds: Thresholds = .production
    ) -> Bool {
        // Explicitly distinguish `.business` (traffic liveness, not a probe) and `.warm`
        // (including warm winning after cold hedge): neither counts as slow-cold degradation.
        guard sample.winner == .cold else { return false }
        let net = netProofMs(of: sample)
        let threshold: UInt64
        if sample.trigger == .stall && sample.hadWarm {
            threshold = warmFallbackColdThresholdMs(lastAdmitMs: lastAdmitMs, thresholds: thresholds)
        } else {
            threshold = directColdThresholdMs(lastAdmitMs: lastAdmitMs, thresholds: thresholds)
        }
        return net >= threshold
    }

    static func isHealthyRecoverySample(
        _ sample: Gateway.ConfirmSample,
        lastAdmitMs: UInt32,
        thresholds: Thresholds = .production
    ) -> Bool {
        switch sample.winner {
        case .warm:
            return !sample.startedCold && UInt64(sample.firstProofMs) <= thresholds.warmHealthyCeilingMs
        case .cold:
            return !isSlowColdSample(sample, lastAdmitMs: lastAdmitMs, thresholds: thresholds)
        case .business:
            return false
        }
    }

    static func evaluate(
        stats: Gateway.HealthStats,
        previous: State?,
        thresholds: Thresholds = .production
    ) -> Evaluation {
        var state: State
        if let previous, previous.generation == stats.generation {
            state = previous
        } else {
            state = State(generation: stats.generation)
        }

        let now = stats.nowMonotonicMs
        let activeSamples = stats.samples.filter { sample in
            guard sample.seq > state.recoveredAfterSeq else { return false }
            guard now >= sample.monotonicMs else { return false }
            return (now - sample.monotonicMs) <= thresholds.windowMs
        }

        let slowSamples = activeSamples.filter {
            isSlowColdSample($0, lastAdmitMs: stats.lastAdmitMs, thresholds: thresholds)
        }
        let slowCount = slowSamples.count

        guard slowCount >= thresholds.slowColdTriggerCount,
              let lastSlowSeq = slowSamples.last?.seq else {
            if state.isDegraded {
                state.isDegraded = false
                state.recoveredAtMonotonicMs = now
            }
            return Evaluation(state: state, activeSlowColdCount: slowCount, nextWindowExpiryMs: nil)
        }

        // Require strictly consecutive healthy recovery proofs after `lastSlowSeq`:
        // any intervening non-healthy sample (e.g. `.business`, warm-after-cold-hedge, or slow warm)
        // resets the consecutive counter to 0. Once `recoveryHealthyCount` consecutive healthy proofs
        // are observed (with no later slow cold sample), break immediately so a trailing `.business`
        // sample arriving before the next poll cannot make batched vs split polling disagree.
        var consecutiveHealthy = 0
        for sample in activeSamples where sample.seq > lastSlowSeq {
            if isHealthyRecoverySample(sample, lastAdmitMs: stats.lastAdmitMs, thresholds: thresholds) {
                consecutiveHealthy += 1
                if consecutiveHealthy >= thresholds.recoveryHealthyCount {
                    break
                }
            } else {
                consecutiveHealthy = 0
            }
        }

        if consecutiveHealthy >= thresholds.recoveryHealthyCount {
            let latestSeq = max(stats.samples.last?.seq ?? 0, stats.totalRounds)
            state.isDegraded = false
            state.recoveredAfterSeq = max(state.recoveredAfterSeq, latestSeq)
            state.recoveredAtMonotonicMs = now
            return Evaluation(state: state, activeSlowColdCount: 0, nextWindowExpiryMs: nil)
        }

        state.isDegraded = true
        let pivotIndex = slowCount - thresholds.slowColdTriggerCount
        let expiryAt = slowSamples[pivotIndex].monotonicMs + thresholds.windowMs + 1
        let remainingMs: UInt64 = expiryAt > now ? (expiryAt - now) : 1
        return Evaluation(
            state: state,
            activeSlowColdCount: slowCount,
            nextWindowExpiryMs: remainingMs
        )
    }
}

/// Retry timing for one account. The caller cancels stability when arming changes or networking
/// stops, and uses the returned monotonic deadline to schedule a stability check.
struct ReconnectBackoff {
    private static let stableDuration: Duration = .seconds(30)

    private(set) var attempts = 0
    private var stability: (epoch: UInt64, deadline: ContinuousClock.Instant)?

    mutating func failed() -> Duration {
        cancelStability()
        if attempts < Int.max { attempts += 1 }
        return .seconds(min(1 << min(attempts, 5), 30))
    }

    mutating func connected(epoch: UInt64, now: ContinuousClock.Instant) -> ContinuousClock.Instant {
        if let stability, stability.epoch == epoch {
            return stability.deadline
        }
        let deadline = now + Self.stableDuration
        stability = (epoch, deadline)
        return deadline
    }

    mutating func clearIfStable(epoch: UInt64, now: ContinuousClock.Instant) -> Bool {
        guard let stability, stability.epoch == epoch, now >= stability.deadline else {
            return false
        }
        attempts = 0
        cancelStability()
        return true
    }

    mutating func cancelStability() {
        stability = nil
    }
}

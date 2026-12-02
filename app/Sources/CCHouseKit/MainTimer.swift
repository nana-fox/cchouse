import Foundation

/// `Timer.scheduledTimer` whose block runs main-actor isolated (timers are scheduled on the main run loop).
@MainActor
func mainTimer(withTimeInterval interval: TimeInterval, repeats: Bool, block: @escaping @MainActor (Timer) -> Void) -> Timer {
    Timer.scheduledTimer(withTimeInterval: interval, repeats: repeats) { t in
        MainActor.assumeIsolated { block(t) }
    }
}

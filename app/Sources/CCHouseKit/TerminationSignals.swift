import Darwin
import Foundation

/// SIGTERM / SIGINT handling that never depends on the main thread being free.
///
/// The signal sources live on their own queue. The first signal asks for a graceful quit (the caller
/// hops to main) and arms a watchdog on this queue; the watchdog, or any further signal, forces the
/// exit. So a wedged or re-entered main thread can delay a quit by at most `grace` seconds, and a
/// second `kill -TERM` always ends the process at once.
final class TerminationSignals: @unchecked Sendable {
    private let queue = DispatchQueue(label: "cchouse.termination")
    private let lock = NSLock()
    private var count = 0
    private var sources: [DispatchSourceSignal] = []
    private let grace: TimeInterval
    private let graceful: @Sendable () -> Void
    private let force: @Sendable () -> Void

    /// `graceful` and `force` run on the termination queue, never on main.
    init(grace: TimeInterval, graceful: @escaping @Sendable () -> Void, force: @escaping @Sendable () -> Void) {
        self.grace = grace
        self.graceful = graceful
        self.force = force
    }

    func install(_ signals: [Int32] = [SIGTERM, SIGINT]) {
        for sig in signals {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            // Signals delivered close together coalesce into one event; `data` is how many arrived.
            src.setEventHandler { [weak self, unowned src] in
                for _ in 0..<max(1, min(Int(src.data), 2)) { self?.received() }
            }
            src.resume()
            sources.append(src)
        }
    }

    /// One delivered signal (internal for tests).
    func received() {
        let n: Int = lock.withLock { count += 1; return count }
        if n == 1 {
            graceful()
            queue.asyncAfter(deadline: .now() + grace) { [force] in force() }
        } else {
            force()
        }
    }

    /// Last resort, safe from any thread: no Xray child outlives us, then leave without running
    /// AppKit / atexit teardown (which may be what is stuck). VirtualMachine.xpc exits with its host.
    static func forceExit(code: Int32 = 0) -> Never {
        XraySupervisor.killAllChildren()
        _exit(code)
    }
}

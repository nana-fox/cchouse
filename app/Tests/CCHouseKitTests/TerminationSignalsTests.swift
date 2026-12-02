import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

/// Regression for the SIGTERM hang (VERIFY-R2 §三 P1): the handler ran NSApp.terminate inside a
/// main-queue block, `.terminateLater` nested AppKit's run loop there, the main queue never drained
/// again, and a second SIGTERM (also a main-queue block) could not get in. Quitting must not depend
/// on the main thread: the watchdog and a second signal force the exit from their own queue.
final class TerminationSignalsTests: XCTestCase {
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var graceful = 0, force = 0
        let forced = DispatchSemaphore(value: 0)
    }

    private func make(grace: TimeInterval, _ box: Box, gracefulViaMain: Bool = false) -> TerminationSignals {
        TerminationSignals(grace: grace, graceful: {
            if gracefulViaMain {
                DispatchQueue.main.async { box.lock.withLock { box.graceful += 1 } }
            } else {
                box.lock.withLock { box.graceful += 1 }
            }
        }, force: {
            box.lock.withLock { box.force += 1 }
            box.forced.signal()
        })
    }

    func testFirstSignalIsGracefulThenWatchdogForces() {
        let box = Box()
        let s = make(grace: 0.3, box)
        s.received()
        XCTAssertEqual(box.lock.withLock { box.graceful }, 1)
        XCTAssertEqual(box.lock.withLock { box.force }, 0, "no force before the grace period")
        XCTAssertEqual(box.forced.wait(timeout: .now() + 3), .success, "watchdog never forced the exit")
        XCTAssertEqual(box.lock.withLock { box.graceful }, 1)
    }

    func testSecondSignalForcesImmediately() {
        let box = Box()
        let s = make(grace: 60, box)
        s.received()
        s.received()
        XCTAssertEqual(box.forced.wait(timeout: .now() + 0.5), .success)
        XCTAssertEqual(box.lock.withLock { box.graceful }, 1)
    }

    /// The exact hang: main is stuck (here: blocked outright), the graceful hop to main never runs.
    /// A real second signal must still force the exit, and so must the watchdog on its own.
    func testRealSignalsForceExitWhileMainIsBlocked() {
        let box = Box()
        let s = make(grace: 60, box, gracefulViaMain: true)
        s.install([SIGUSR2])
        defer { signal(SIGUSR2, SIG_DFL) }
        Thread.sleep(forTimeInterval: 0.2) // the source registers asynchronously after resume()
        kill(getpid(), SIGUSR2)
        Thread.sleep(forTimeInterval: 0.2)
        kill(getpid(), SIGUSR2)
        // Main stays blocked in this wait; the signal queue alone must deliver `force`.
        XCTAssertEqual(box.forced.wait(timeout: .now() + 3), .success, "second signal needed the main thread")
        XCTAssertEqual(box.lock.withLock { box.graceful }, 0, "graceful hop could not have run with main blocked")
        withExtendedLifetime(s) {} // the app keeps it in AppDelegate.signals; ARC must not drop it early here

        let box2 = Box()
        make(grace: 0.3, box2, gracefulViaMain: true).received()
        XCTAssertEqual(box2.forced.wait(timeout: .now() + 3), .success, "watchdog needed the main thread")
    }

    /// The forced exit kills every Xray child, not just the ones a (possibly stuck) runtime remembers.
    func testKillAllChildrenKillsTrackedProcesses() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try p.run()
        XraySupervisor.track(p.processIdentifier)
        XCTAssertTrue(XraySupervisor.liveChildren.contains(p.processIdentifier))
        XraySupervisor.killAllChildren()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationReason, .uncaughtSignal)
        XCTAssertEqual(p.terminationStatus, SIGKILL)
        XCTAssertFalse(XraySupervisor.liveChildren.contains(p.processIdentifier))
    }
}

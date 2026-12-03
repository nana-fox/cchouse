import XCTest
@testable import CCHouseKit

final class ReconnectBackoffTests: XCTestCase {
    func testOnlyContinuouslyConnectedEpochResetsAttempts() {
        let start = ContinuousClock.now
        var backoff = ReconnectBackoff()
        XCTAssertEqual(backoff.failed(), .seconds(2))
        XCTAssertEqual(backoff.connected(epoch: 1, now: start), start + .seconds(30))
        XCTAssertFalse(backoff.clearIfStable(epoch: 1, now: start + .seconds(29)))
        XCTAssertEqual(backoff.failed(), .seconds(4))
        XCTAssertEqual(backoff.connected(epoch: 2, now: start + .seconds(29)), start + .seconds(59))
        XCTAssertFalse(backoff.clearIfStable(epoch: 1, now: start + .seconds(30)))
        XCTAssertTrue(backoff.clearIfStable(epoch: 2, now: start + .seconds(59)))
        XCTAssertEqual(backoff.failed(), .seconds(2))
    }

    func testCancellationAndRepeatedCallbacksDoNotResetTheWrongEpoch() {
        let start = ContinuousClock.now
        var backoff = ReconnectBackoff()
        for seconds in [2, 4, 8, 16, 30, 30] {
            XCTAssertEqual(backoff.failed(), .seconds(seconds))
        }
        let first = backoff.connected(epoch: 7, now: start)
        XCTAssertEqual(backoff.connected(epoch: 7, now: start + .seconds(10)), first)
        backoff.cancelStability()
        XCTAssertFalse(backoff.clearIfStable(epoch: 7, now: start + .seconds(30)))
        XCTAssertEqual(backoff.failed(), .seconds(30))
    }
}

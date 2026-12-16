import CCHCore
import Darwin
import Foundation
import XCTest

final class XraySlidingWindowTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cch-xray-win-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testUpstreamConnectAndDNSFailuresDoNotTriggerDegradedButKeepCounts() throws {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let url = dir.appendingPathComponent("xray.log")
        let log = try XrayDiagnosticLog(url: url, limit: 64 * 1024, clock: { now })

        let lines = [
            "[Error] failed to dial 192.0.2.1: i/o timeout\n",
            "[Error] failed to dial 192.0.2.2: EOF\n",
            "[Error] failed to dial 192.0.2.3: connection reset by peer\n",
            "[Error] dns lookup failed for example.invalid\n",
            "[Error] failed to open connection: timeout\n",
            "[Error] failed to dial 192.0.2.4: connection reset\n",
            "[Error] failed to dial 192.0.2.5: eof\n",
            "[Error] dns lookup failed for sub.example.invalid\n",
            "[Error] failed to dial 192.0.2.6: connection refused\n",
            "[Error] failed to dial 192.0.2.7: timed out\n",
        ]
        for line in lines {
            now = now.addingTimeInterval(2)
            log.feed(Data(line.utf8))
        }

        let summary = log.recentFailures()
        XCTAssertEqual(summary.windowSeconds, 60)
        XCTAssertEqual(summary.upstreamConnectCount, 10)
        XCTAssertEqual(summary.tlsOrAuthCount, 0)
        XCTAssertEqual(summary.byCategory["连接上游失败"], 8)
        XCTAssertEqual(summary.byCategory["域名解析失败"], 2)
        XCTAssertFalse(summary.isHighFrequencyDegraded, "upstream connect / DNS errors must not trigger degraded")
        XCTAssertNil(log.degradedTimeRemaining())

        // On-disk log still collapses consecutive identical repeats and keeps 0600 + category-only lines.
        let disk = try String(contentsOf: url, encoding: .utf8)
        let diskLines = disk.split(separator: "\n").map(String.init)
        XCTAssertEqual(diskLines.count, 5, "consecutive 连接上游失败 lines collapse on disk")
        XCTAssertFalse(disk.contains("192.0.2."))
        XCTAssertFalse(disk.contains("example.invalid"))
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
    }

    func testBroadTLSAndHandshakeFailuresDoNotTriggerDegraded() throws {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let url = dir.appendingPathComponent("broad-tls.log")
        let log = try XrayDiagnosticLog(url: url, clock: { now })

        log.feed(Data("[Error] reality: handshake failed for secret-token-1\n".utf8))
        now = now.addingTimeInterval(5)
        log.feed(Data("[Warning] common/errors: tls handshake rejected\n".utf8))

        let summary = log.recentFailures()
        XCTAssertEqual(summary.byCategory["TLS/REALITY 握手失败"], 2)
        XCTAssertEqual(summary.tlsOrAuthCount, 0)
        XCTAssertEqual(summary.upstreamConnectCount, 0)
        XCTAssertFalse(summary.isHighFrequencyDegraded, "broad TLS/handshake failures must not trigger degraded")
        XCTAssertNil(log.degradedTimeRemaining())

        let disk = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(disk.contains("secret-token-1"))
        XCTAssertEqual(disk.split(separator: "\n").count, 1)
    }

    func testMixedTLSAndAuthLineClassifiesAsUpstreamAuthFailure() throws {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let url = dir.appendingPathComponent("mixed-tls-auth.log")
        let log = try XrayDiagnosticLog(url: url, clock: { now })

        let mixed1 = "[Error] tls handshake: upstream auth failed for secret-pass\n"
        let mixed2 = "[Error] reality tls authentication failed: invalid user\n"
        XCTAssertEqual(XrayDiagnostics.category(of: mixed1), "上游认证失败")
        XCTAssertEqual(XrayDiagnostics.category(of: mixed2), "上游认证失败")

        log.feed(Data(mixed1.utf8))
        let first = log.recentFailures()
        XCTAssertEqual(first.byCategory["上游认证失败"], 1)
        XCTAssertNil(first.byCategory["TLS/REALITY 握手失败"])
        XCTAssertEqual(first.tlsOrAuthCount, 1)
        XCTAssertFalse(first.isHighFrequencyDegraded)

        now = now.addingTimeInterval(5)
        log.feed(Data(mixed2.utf8))
        let second = log.recentFailures()
        XCTAssertEqual(second.byCategory["上游认证失败"], 2)
        XCTAssertEqual(second.tlsOrAuthCount, 2)
        XCTAssertTrue(second.isHighFrequencyDegraded)
        XCTAssertEqual(try XCTUnwrap(log.degradedTimeRemaining()), 180, accuracy: 0.001)

        let disk = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(disk.contains("secret-pass"))
    }

    func testConfirmedConfigRealityAndAuthFailureThresholds() throws {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let cases: [(String, String)] = [
            ("[Error] received real certificate from fallback host\n", "REALITY 校验失败（收到真实证书：pbk/sni/sid 不匹配或被重定向）"),
            ("[Error] upstream auth failed: bad password secret-pass\n", "上游认证失败"),
            ("[Error] failed to parse config: unknown field foo\n", "配置被拒绝"),
        ]

        for (idx, item) in cases.enumerated() {
            now = Date(timeIntervalSince1970: 1_700_000_000)
            let url = dir.appendingPathComponent("tls-\(idx).log")
            let log = try XrayDiagnosticLog(url: url, clock: { now })

            log.feed(Data(item.0.utf8))
            let first = log.recentFailures()
            XCTAssertEqual(first.tlsOrAuthCount, 1, item.1)
            XCTAssertEqual(first.upstreamConnectCount, 0, item.1)
            XCTAssertEqual(first.byCategory[item.1], 1, item.1)
            XCTAssertFalse(first.isHighFrequencyDegraded, "1 confirmed failure must not trigger degraded")
            XCTAssertNil(log.degradedTimeRemaining())

            now = now.addingTimeInterval(5)
            log.feed(Data(item.0.utf8))
            let second = log.recentFailures()
            XCTAssertEqual(second.tlsOrAuthCount, 2, item.1)
            XCTAssertEqual(second.byCategory[item.1], 2, item.1)
            XCTAssertTrue(second.isHighFrequencyDegraded, "2 confirmed failures must trigger degraded")
            XCTAssertEqual(try XCTUnwrap(log.degradedTimeRemaining()), 180, accuracy: 0.001)

            let disk = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(disk.contains("secret-pass"))
            XCTAssertEqual(disk.split(separator: "\n").count, 1, "consecutive identical lines remain folded on disk")
        }
    }

    func testFixed180SecondLatchDoesNotExtendAndRequiresFreshEventsAfterExpiry() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var now = base
        let url = dir.appendingPathComponent("latch.log")
        let log = try XrayDiagnosticLog(url: url, clock: { now })

        // Arm the 180s latch at t=5 (threshold 2 reached with events at t=0 and t=5).
        log.feed(Data("[Error] upstream auth failed\n".utf8))
        XCTAssertFalse(log.recentFailures().isHighFrequencyDegraded)

        now = base.addingTimeInterval(5)
        log.feed(Data("[Error] upstream auth failed\n".utf8))
        XCTAssertTrue(log.recentFailures().isHighFrequencyDegraded)
        XCTAssertEqual(try XCTUnwrap(log.degradedTimeRemaining()), 180, accuracy: 0.001)

        // At t=70 the 60s sliding window is empty, but the fixed 180s latch remains active until t=185.
        now = base.addingTimeInterval(70)
        let at70 = log.recentFailures()
        XCTAssertEqual(at70.tlsOrAuthCount, 0)
        XCTAssertTrue(at70.byCategory.isEmpty)
        XCTAssertTrue(at70.isHighFrequencyDegraded)
        XCTAssertEqual(try XCTUnwrap(log.degradedTimeRemaining()), 115, accuracy: 0.001)

        // Continuously feeding identical failures during the latch must NOT extend expiry beyond t=185.
        for offset in [130, 150, 170, 175, 180] {
            now = base.addingTimeInterval(TimeInterval(offset))
            log.feed(Data("[Error] upstream auth failed\n".utf8))
        }
        XCTAssertTrue(log.recentFailures().isHighFrequencyDegraded)
        XCTAssertEqual(try XCTUnwrap(log.degradedTimeRemaining()), 5, accuracy: 0.001)

        // At t=184, 1 second remains.
        now = base.addingTimeInterval(184)
        XCTAssertTrue(log.recentFailures().isHighFrequencyDegraded)
        XCTAssertEqual(try XCTUnwrap(log.degradedTimeRemaining()), 1, accuracy: 0.001)

        // At t=185 (exactly 180s after arming), latch expires cleanly and MUST NOT re-arm on in-latch events.
        now = base.addingTimeInterval(185)
        let at185 = log.recentFailures()
        XCTAssertEqual(at185.tlsOrAuthCount, 5, "in-window counts remain accurate for diagnostics")
        XCTAssertFalse(at185.isHighFrequencyDegraded, "latch must expire at 180s without re-arming from old events")
        XCTAssertNil(log.degradedTimeRemaining())

        // A single new failure after expiry must NOT combine with pre-expiry failures.
        now = base.addingTimeInterval(186)
        log.feed(Data("[Error] upstream auth failed\n".utf8))
        XCTAssertFalse(log.recentFailures().isHighFrequencyDegraded)
        XCTAssertNil(log.degradedTimeRemaining())

        // A second new failure within 60s after expiry re-arms a fresh 180s latch (t=190 -> t=370).
        now = base.addingTimeInterval(190)
        log.feed(Data("[Error] upstream auth failed\n".utf8))
        XCTAssertTrue(log.recentFailures().isHighFrequencyDegraded)
        XCTAssertEqual(try XCTUnwrap(log.degradedTimeRemaining()), 180, accuracy: 0.001)

        // Direct feed right at/after expiry without polling recentFailures() first must still expire
        // the old latch cleanly and not immediately re-arm on a single post-expiry event.
        now = base.addingTimeInterval(360)
        log.feed(Data("[Error] upstream auth failed\n".utf8))
        now = base.addingTimeInterval(370)
        log.feed(Data("[Error] upstream auth failed\n".utf8))
        XCTAssertFalse(log.recentFailures().isHighFrequencyDegraded)
        XCTAssertNil(log.degradedTimeRemaining())
    }

    func testResetDegradedWindowClearsLatchAndAdvancesBaseline() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var now = base
        let url = dir.appendingPathComponent("reset.log")
        let log = try XrayDiagnosticLog(url: url, clock: { now })

        // 1) Active latch is cleared immediately on reset while keeping diagnostic counts.
        log.feed(Data("[Error] upstream auth failed\n".utf8))
        log.feed(Data("[Error] upstream auth failed\n".utf8))
        XCTAssertTrue(log.recentFailures().isHighFrequencyDegraded)

        log.resetDegradedWindow()
        let afterReset = log.recentFailures()
        XCTAssertFalse(afterReset.isHighFrequencyDegraded)
        XCTAssertNil(log.degradedTimeRemaining())
        XCTAssertEqual(afterReset.byCategory["上游认证失败"], 2)

        // 2) A single post-reset event (even at the same timestamp) must not combine with pre-reset events.
        log.feed(Data("[Error] upstream auth failed\n".utf8))
        XCTAssertFalse(log.recentFailures().isHighFrequencyDegraded)

        // 3) A second post-reset event re-arms the 180s latch.
        now = base.addingTimeInterval(1)
        log.feed(Data("[Error] upstream auth failed\n".utf8))
        XCTAssertTrue(log.recentFailures().isHighFrequencyDegraded)
        XCTAssertEqual(try XCTUnwrap(log.degradedTimeRemaining()), 180, accuracy: 0.001)
    }

    func testNonFailureLinesDoNotAffectSlidingWindow() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let url = dir.appendingPathComponent("non-fail.log")
        let log = try XrayDiagnosticLog(url: url, clock: { now })
        for _ in 0..<10 {
            log.feed(Data("""
            Xray 26.11.9 started
            [Info] transport/internet/tcp: dialing TCP to tcp:192.0.2.7:443
            [Warning] common/errors: WebSocket transport is deprecated
            """.utf8))
        }
        let summary = log.recentFailures()
        XCTAssertEqual(summary, .empty)
        XCTAssertFalse(summary.isHighFrequencyDegraded)
    }

    func testForkAppendingStartsFreshSlidingWindowAndPreservesDiskCap() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let url = dir.appendingPathComponent("fork.log")
        let first = try XrayDiagnosticLog(url: url, limit: 256, clock: { now })

        for _ in 0..<2 {
            first.feed(Data("[Error] upstream auth failed\n".utf8))
        }
        XCTAssertTrue(first.recentFailures().isHighFrequencyDegraded)
        XCTAssertNotNil(first.degradedTimeRemaining())

        let second = first.forkAppending()
        XCTAssertEqual(second.recentFailures(), .empty)
        XCTAssertFalse(second.recentFailures().isHighFrequencyDegraded)
        XCTAssertNil(second.degradedTimeRemaining())
        XCTAssertEqual(second.failures, [])

        // Shared byte budget still caps the underlying file across forks.
        for _ in 0..<100 {
            second.feed(Data("[Error] failed to dial 192.0.2.2: timeout\n[Warning] w\n".utf8))
        }
        let data = try Data(contentsOf: url)
        XCTAssertLessThanOrEqual(data.count, 256)
    }

    func testCallbackInvokedOutsideLock() throws {
        final class Box: @unchecked Sendable {
            var log: XrayDiagnosticLog?
            var observed: [Int] = []
        }
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let url = dir.appendingPathComponent("cb.log")
        let box = Box()
        let log = try XrayDiagnosticLog(url: url, clock: { now }) {
            // Re-entering recentFailures() inside the callback proves the lock is not held.
            if let summary = box.log?.recentFailures() {
                box.observed.append(summary.upstreamConnectCount)
            }
        }
        box.log = log
        for _ in 0..<3 {
            log.feed(Data("[Error] failed to dial 192.0.2.1: timeout\n".utf8))
        }
        XCTAssertEqual(box.observed, [1, 2, 3])
    }
}

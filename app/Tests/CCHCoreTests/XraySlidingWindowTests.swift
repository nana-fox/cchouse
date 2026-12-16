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

    func testUpstreamConnectThresholdAndConsecutiveFolding() throws {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let url = dir.appendingPathComponent("xray.log")
        let log = try XrayDiagnosticLog(url: url, limit: 64 * 1024, clock: { now })

        // 4 upstream failures (including consecutive identical lines + DNS failure): not degraded yet.
        for i in 0..<3 {
            now = now.addingTimeInterval(1)
            log.feed(Data("[Error] failed to dial 192.0.2.\(i): i/o timeout\n".utf8))
        }
        now = now.addingTimeInterval(1)
        log.feed(Data("[Error] dns lookup failed for example.invalid\n".utf8))

        let atFour = log.recentFailures()
        XCTAssertEqual(atFour.windowSeconds, 60)
        XCTAssertEqual(atFour.upstreamConnectCount, 4)
        XCTAssertEqual(atFour.tlsOrAuthCount, 0)
        XCTAssertEqual(atFour.byCategory["连接上游失败"], 3)
        XCTAssertEqual(atFour.byCategory["域名解析失败"], 1)
        XCTAssertFalse(atFour.isHighFrequencyDegraded)
        XCTAssertNil(log.degradedTimeRemaining())

        // 5th upstream failure reaches threshold.
        now = now.addingTimeInterval(1)
        log.feed(Data("[Error] failed to dial 192.0.2.9: connection refused\n".utf8))
        let atFive = log.recentFailures()
        XCTAssertEqual(atFive.upstreamConnectCount, 5)
        XCTAssertEqual(atFive.byCategory["连接上游失败"], 4)
        XCTAssertEqual(atFive.byCategory["域名解析失败"], 1)
        XCTAssertTrue(atFive.isHighFrequencyDegraded)

        // On-disk log still collapses consecutive identical repeats and keeps 0600 + category-only lines.
        let disk = try String(contentsOf: url, encoding: .utf8)
        let diskLines = disk.split(separator: "\n").map(String.init)
        XCTAssertEqual(diskLines.count, 3, "3 consecutive 连接上游失败 fold into 1 on disk, then 域名解析失败, then 连接上游失败")
        XCTAssertFalse(disk.contains("192.0.2."))
        XCTAssertFalse(disk.contains("example.invalid"))
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
    }

    func testTLSAndAuthFailureThresholds() throws {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let cases: [(String, String)] = [
            ("[Error] reality: handshake failed for secret-token-1\n", "TLS/REALITY 握手失败"),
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
            XCTAssertFalse(first.isHighFrequencyDegraded, "1 TLS/auth failure must not trigger degraded")

            now = now.addingTimeInterval(5)
            log.feed(Data(item.0.utf8))
            let second = log.recentFailures()
            XCTAssertEqual(second.tlsOrAuthCount, 2, item.1)
            XCTAssertEqual(second.byCategory[item.1], 2, item.1)
            XCTAssertTrue(second.isHighFrequencyDegraded, "2 TLS/auth failures must trigger degraded")

            let disk = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(disk.contains("secret-token-1"))
            XCTAssertFalse(disk.contains("secret-pass"))
            XCTAssertEqual(disk.split(separator: "\n").count, 1, "consecutive identical lines remain folded on disk")
        }
    }

    func testSlidingWindowExpiryAndDegradedTimeRemaining() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var now = base
        let url = dir.appendingPathComponent("expiry.log")
        let log = try XrayDiagnosticLog(url: url, clock: { now })

        // Record 5 upstream connect failures at t=0, 10, 20, 30, 40.
        for offset in stride(from: 0, through: 40, by: 10) {
            now = base.addingTimeInterval(TimeInterval(offset))
            log.feed(Data("[Error] failed to dial 192.0.2.1: timeout\n".utf8))
        }
        XCTAssertTrue(log.recentFailures().isHighFrequencyDegraded)
        // Oldest of the 5 is at t=0, so at t=40 it expires in 20s (at t=60).
        let remainingAt40 = try XCTUnwrap(log.degradedTimeRemaining())
        XCTAssertEqual(remainingAt40, 20, accuracy: 0.001)

        // At t=59, all 5 are still inside the 60s window.
        now = base.addingTimeInterval(59)
        XCTAssertEqual(log.recentFailures().upstreamConnectCount, 5)
        XCTAssertTrue(log.recentFailures().isHighFrequencyDegraded)
        XCTAssertEqual(try XCTUnwrap(log.degradedTimeRemaining()), 1, accuracy: 0.001)

        // At t=60, the t=0 event expires -> 4 remain -> no longer degraded.
        now = base.addingTimeInterval(60)
        let at60 = log.recentFailures()
        XCTAssertEqual(at60.upstreamConnectCount, 4)
        XCTAssertFalse(at60.isHighFrequencyDegraded)
        XCTAssertNil(log.degradedTimeRemaining())

        // At t=100, all events have expired.
        now = base.addingTimeInterval(100)
        let at100 = log.recentFailures()
        XCTAssertEqual(at100.upstreamConnectCount, 0)
        XCTAssertTrue(at100.byCategory.isEmpty)
        XCTAssertFalse(at100.isHighFrequencyDegraded)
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

        for _ in 0..<5 {
            first.feed(Data("[Error] failed to dial 192.0.2.1: i/o timeout\n".utf8))
        }
        XCTAssertTrue(first.recentFailures().isHighFrequencyDegraded)

        let second = first.forkAppending()
        XCTAssertEqual(second.recentFailures(), .empty)
        XCTAssertFalse(second.recentFailures().isHighFrequencyDegraded)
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

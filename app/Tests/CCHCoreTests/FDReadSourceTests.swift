import CCHCore
import Darwin
import Foundation
import XCTest

/// #111: the shared read side of a connection fd. Real socketpairs and pipes; the test plays the peer.
final class FDReadSourceTests: XCTestCase {
    /// Thread-safe record of what the source delivered, and whether anything arrived too late.
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()
        private var ends = 0
        private var closed = false
        private var late = 0
        func data(_ d: Data) { lock.withLock { if closed { late += 1 }; bytes.append(d) } }
        func end() { lock.withLock { if closed { late += 1 }; ends += 1 } }
        func markReleased() { lock.withLock { closed = true } }
        var received: Data { lock.withLock { bytes } }
        var endCount: Int { lock.withLock { ends } }
        var lateCallbacks: Int { lock.withLock { late } }
    }

    private func pair() -> (Int32, Int32) {
        var sv: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        var one: Int32 = 1
        for f in sv { _ = setsockopt(f, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) }
        return (sv[0], sv[1])
    }

    private func source(_ fd: Int32, _ probe: Probe) -> FDReadSource {
        FDReadSource(fd: fd, label: "test.fdreader", onData: { probe.data($0) }, onEnd: { probe.end() })
    }

    @discardableResult
    private func wait(_ timeout: TimeInterval = 5, until cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if cond() { return true }; usleep(2_000) }
        return cond()
    }

    private func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0, errno == EINTR { continue }
                XCTAssertGreaterThan(n, 0); if n <= 0 { return }
                off += n
            }
        }
    }

    private func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }

    func testDeliversBytesInOrderThenEndsOnce() {
        let (a, b) = pair()
        defer { close(a) }
        let probe = Probe()
        let reader = source(a, probe)
        let payload = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) }) // many chunks
        writeAll(b, payload)
        close(b)
        XCTAssertTrue(wait { probe.endCount == 1 })
        XCTAssertEqual(probe.received, payload)
        // EOF must not re-fire (the old EOF event flood) nor deliver anything more.
        let before = cpuSeconds()
        usleep(300_000)
        XCTAssertLessThan(cpuSeconds() - before, 0.15, "EOF event flood")
        XCTAssertEqual(probe.endCount, 1)
        reader.cancelAndWait() // still returns after the source stopped itself
        reader.cancelAndWait() // idempotent
    }

    func testPipeUsesPlainRead() {
        var p: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&p), 0)
        defer { close(p[0]) }
        let probe = Probe()
        let reader = source(p[0], probe)
        writeAll(p[1], Data("hello".utf8))
        close(p[1])
        XCTAssertTrue(wait { probe.endCount == 1 })
        XCTAssertEqual(probe.received, Data("hello".utf8))
        reader.cancelAndWait()
    }

    /// After cancelAndWait returns no callback runs and the fd is never read again — the caller may
    /// close it and the number may be reused by an unrelated connection.
    func testCancelBeforeEOFStopsEverything() {
        let (a, b) = pair()
        defer { close(b) }
        let probe = Probe()
        let reader = source(a, probe)
        writeAll(b, Data("first".utf8))
        XCTAssertTrue(wait { probe.received.count == 5 })
        reader.cancelAndWait()
        probe.markReleased()
        close(a)

        // Reuse: a new socket very likely takes the same fd number; its bytes must stay unread.
        let (c, d) = pair()
        defer { close(c); close(d) }
        writeAll(d, Data("other account".utf8))
        usleep(200_000)
        XCTAssertEqual(probe.lateCallbacks, 0)
        XCTAssertEqual(probe.endCount, 0)
        var avail: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(c, SOL_SOCKET, SO_NREAD, &avail, &len)
        XCTAssertEqual(avail, 13, "the cancelled source read from a reused fd")
    }

    /// Release log for FDConnection: count, thread, and whether the writer was drained first.
    private final class Releases: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [(main: Bool, writerDead: Bool)] = []
        func record(_ writer: SerialFDWriter) { lock.withLock { log.append((Thread.isMainThread, writer.isCancelled)) } }
        var all: [(main: Bool, writerDead: Bool)] { lock.withLock { log } }
    }

    private func connection(_ a: Int32, _ probe: Probe, _ releases: Releases) -> FDConnection {
        let writer = SerialFDWriter(fd: a, generation: 1, label: "test.fdconn.write")
        return FDConnection(reader: source(a, probe), writer: writer,
                            release: { releases.record(writer); probe.markReleased(); close(a) })
    }

    func testConnectionTearDownRunsInOrderOnce() {
        let (a, b) = pair()
        defer { close(b) }
        let probe = Probe(), releases = Releases()
        let conn = connection(a, probe, releases)
        conn.writer.write(Data("x".utf8))
        conn.tearDown()
        conn.tearDown()
        XCTAssertEqual(releases.all.count, 1)
        XCTAssertEqual(releases.all.first?.writerDead, true, "release before the writer was drained")
        XCTAssertEqual(fcntl(a, F_GETFD), -1)
        withExtendedLifetime(conn) {}
        XCTAssertEqual(releases.all.count, 1, "deinit after tearDown must not release again")
    }

    /// The owner dropped a live connection without tearDown (#111 review): deinit on main runs the
    /// full sequence synchronously.
    func testConnectionDeinitOnMainReleasesOnce() {
        let (a, b) = pair()
        defer { close(b) }
        let probe = Probe(), releases = Releases()
        var conn: FDConnection? = connection(a, probe, releases)
        weak var gone: FDConnection?
        gone = conn
        conn = nil
        XCTAssertNil(gone)
        XCTAssertEqual(releases.all.count, 1)
        XCTAssertEqual(releases.all.first?.main, true)
        XCTAssertEqual(releases.all.first?.writerDead, true)
        XCTAssertEqual(fcntl(a, F_GETFD), -1)
    }

    /// Last reference dropped off main: the releasing thread does not wait on main; the sequence
    /// runs once on the main queue.
    func testConnectionDeinitOffMainReleasesOnceOnMain() {
        let (a, b) = pair()
        defer { close(b) }
        let probe = Probe(), releases = Releases()
        var conn: FDConnection? = connection(a, probe, releases)
        let mainDropped = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { [conn] in
            mainDropped.wait()
            _ = conn // this block holds the last reference; it is released on this thread
        }
        conn = nil
        XCTAssertTrue(releases.all.isEmpty, "main still had to drop only its own reference")
        mainDropped.signal()
        let end = Date().addingTimeInterval(5)
        while releases.all.isEmpty, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(releases.all.count, 1)
        XCTAssertEqual(releases.all.first?.main, true, "release must run on main")
        XCTAssertEqual(releases.all.first?.writerDead, true)
        XCTAssertEqual(fcntl(a, F_GETFD), -1)
    }

    /// The #111 race at the CCHCore layer: the peer floods while the owner tears down at a random
    /// moment, in the production order (cancel reader → drain writer → release). Not one callback
    /// may arrive after release, and EOF reports at most once.
    func testTeardownRacingFloodNeverCallsBackAfterRelease() {
        let iterations = Int(ProcessInfo.processInfo.environment["CCH_FDREAD_STRESS"] ?? "") ?? 2_000
        let chunk = Data(repeating: 0x5A, count: 1024)
        var late = 0
        for i in 0..<iterations {
            let (a, b) = pair()
            let probe = Probe()
            let reader = source(a, probe)
            let writer = SerialFDWriter(fd: a, generation: i, label: "test.fdwriter")
            let stop = DispatchSemaphore(value: 0)
            let flooding = DispatchGroup()
            flooding.enter()
            DispatchQueue.global().async {
                defer { flooding.leave() }
                var sink = [UInt8](repeating: 0, count: 4096)
                while stop.wait(timeout: .now()) == .timedOut {
                    let n = chunk.withUnsafeBytes { send(b, $0.baseAddress!, $0.count, MSG_DONTWAIT) }
                    if n < 0, errno != EAGAIN, errno != EINTR { return }
                    _ = recv(b, &sink, sink.count, MSG_DONTWAIT)
                }
            }
            for _ in 0..<4 { writer.write(chunk) }
            usleep(useconds_t.random(in: 0...200))
            // Sometimes EOF races the teardown too. Stop the flood thread before closing its fd.
            if i % 5 == 4 { stop.signal(); flooding.wait(); close(b) }

            reader.cancelAndWait()
            writer.cancelAndDrain()
            probe.markReleased()
            close(a)
            reader.cancelAndWait() // a second teardown path must not release again

            if i % 5 != 4 { stop.signal(); flooding.wait(); close(b) }
            usleep(50)
            XCTAssertLessThanOrEqual(probe.endCount, 1, "iteration \(i): onEnd fired more than once")
            late += probe.lateCallbacks
        }
        XCTAssertEqual(late, 0, "callbacks after the fd was released")
    }
}

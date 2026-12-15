@testable import CCHCLI
import CCHCore
import Darwin
import XCTest

final class AttachSessionTests: XCTestCase {
    func testPipeKeepsSeparateBinaryStreamsAndReturnsGuestExit() throws {
        let stdout = Pipe(), stderr = Pipe()
        let out = Data([0, 0xFF, 10]) + Data("\u{1b}]52;c;literal\u{7}".utf8)
        let err = Data([0xFE, 0, 13, 10])
        let code = try drive([.data(out), PTYFrame(.stderr, err), exit(130)], output: stdout.fileHandleForWriting.fileDescriptor,
                             error: stderr.fileHandleForWriting.fileDescriptor)
        XCTAssertEqual(code, 130)
        try stdout.fileHandleForWriting.close()
        try stderr.fileHandleForWriting.close()
        XCTAssertEqual(stdout.fileHandleForReading.readDataToEndOfFile(), out)
        XCTAssertEqual(stderr.fileHandleForReading.readDataToEndOfFile(), err)
    }

    func testBackpressureWithErrorBehindMoreDataAborts() throws {
        try withFullPipe { fd in
            let bytes = Data(repeating: 0x41, count: 4096)
            let started = DispatchTime.now()
            let code = try drive([.data(bytes), .data(bytes), error()], output: fd)
            XCTAssertEqual(code, 125)
            XCTAssertGreaterThanOrEqual(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds, 60_000_000)
        }
    }

    func testExitZeroWithUndeliverableTailIsFailure() throws {
        try withFullPipe { fd in
            let code = try drive([.data(Data("tail".utf8)), exit(0)], output: fd)
            XCTAssertEqual(code, 125)
        }
    }

    func testErrorAfterQueuedOutputUsesSeparateBound() throws {
        try withFullPipe { fd in
            let start = DispatchTime.now().uptimeNanoseconds
            let code = try drive([.data(Data("tail".utf8)), error()], output: fd,
                                 limits: .init(outputBytes: 4096, noProgress: 2, errorFlush: 0.06))
            XCTAssertEqual(code, 125)
            XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - start, 1_000_000_000)
        }
    }

    func testMalformedExitWindowOverflowAndUnannouncedEOFNeverSucceed() throws {
        let invalid: [[PTYFrame]] = [
            [PTYFrame(.exit, Data(#"{"code":false}"#.utf8))],
            [PTYFrame(.exit, Data(#"{"code":"0"}"#.utf8))],
            [PTYFrame(.exit, Data(#"{"code":1.5}"#.utf8))],
            [PTYFrame(.exit, Data(#"{"code":0.0}"#.utf8))],
            [PTYFrame(.exit, Data("{}".utf8))],
            [PTYFrame(.window, Data(#"{"bytes":0}"#.utf8)), exit(0)],
            [PTYFrame(.window, Data(#"{"bytes":262144}"#.utf8)), PTYFrame(.window, Data(#"{"bytes":1}"#.utf8)), exit(0)],
            [.data(Data("EOF".utf8))], [error()], [exit(0), .data(Data("after exit".utf8))],
        ]
        for frames in invalid { XCTAssertEqual(try drive(frames), 125) }
        XCTAssertEqual(try drive([exit(0)]), 0)
    }

    func testIOWriteAllWaitsForPolloutInsteadOfBusySpinningOnEAGAIN() throws {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw POSIXError(.EIO) }
        defer { fds.forEach { close($0) } }
        let readFD = fds[0], writeFD = fds[1]
        XCTAssertEqual(fcntl(writeFD, F_SETFL, fcntl(writeFD, F_GETFL) | O_NONBLOCK), 0)

        // Fill the pipe buffer completely so the next write hits EAGAIN.
        let fill = [UInt8](repeating: 0x55, count: 4096)
        var filled = 0
        while filled < 4 * (1 << 20) {
            let n = fill.withUnsafeBytes { Darwin.write(writeFD, $0.baseAddress, $0.count) }
            if n < 0 && errno == EAGAIN { break }
            XCTAssertGreaterThan(n, 0)
            filled += n
        }
        XCTAssertGreaterThan(filled, 0)

        let payload = Data((0..<16_384).map { UInt8($0 & 0xFF) })
        let writerDone = expectation(description: "IO.writeAll finished")
        var writeOK = false
        var threadCPUNanos: UInt64 = 0

        Thread.detachNewThread {
            var startTS = timespec()
            var endTS = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &startTS)
            writeOK = IO.writeAll(writeFD, payload)
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &endTS)
            let s = UInt64(startTS.tv_sec) * 1_000_000_000 + UInt64(startTS.tv_nsec)
            let e = UInt64(endTS.tv_sec) * 1_000_000_000 + UInt64(endTS.tv_nsec)
            threadCPUNanos = e >= s ? e - s : 0
            writerDone.fulfill()
        }

        // Hold the pipe full for 150ms so a busy-spin loop would burn ~150ms CPU.
        usleep(150_000)

        var drained = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        let expectedTotal = filled + payload.count
        while drained.count < expectedTotal {
            let n = Darwin.read(readFD, &buf, buf.count)
            XCTAssertGreaterThan(n, 0)
            drained.append(contentsOf: buf[0..<n])
        }

        wait(for: [writerDone], timeout: 5)
        XCTAssertTrue(writeOK)
        XCTAssertEqual(drained.suffix(payload.count), payload)
        // Waiting on POLLOUT should consume almost zero CPU (< 30ms for 150ms blocked wall time).
        XCTAssertLessThan(threadCPUNanos, 30_000_000, "IO.writeAll busy-spun for \(threadCPUNanos / 1_000_000)ms CPU")
    }

    func testIOWriteAllReturnsFalseWhenPeerClosesWhileBlockedOnEAGAIN() throws {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw POSIXError(.EIO) }
        var readFD: Int32 = fds[0]
        let writeFD: Int32 = fds[1]
        defer {
            if readFD >= 0 { close(readFD) }
            close(writeFD)
        }
        let previousSigPipe = signal(SIGPIPE, SIG_IGN)
        defer { signal(SIGPIPE, previousSigPipe) }
        XCTAssertEqual(fcntl(writeFD, F_SETFL, fcntl(writeFD, F_GETFL) | O_NONBLOCK), 0)

        let fill = [UInt8](repeating: 0x33, count: 4096)
        while true {
            let n = fill.withUnsafeBytes { Darwin.write(writeFD, $0.baseAddress, $0.count) }
            if n < 0 && errno == EAGAIN { break }
            XCTAssertGreaterThan(n, 0)
        }

        let writerDone = expectation(description: "IO.writeAll failed on closed peer")
        var writeOK = true
        Thread.detachNewThread {
            writeOK = IO.writeAll(writeFD, Data(repeating: 0x42, count: 8192))
            writerDone.fulfill()
        }

        usleep(50_000)
        close(readFD)
        readFD = -1

        wait(for: [writerDone], timeout: 3)
        XCTAssertFalse(writeOK)
    }

    func testIdleSessionHasZeroPeriodicWakeups() throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.ENOTSOCK) }
        defer { fds.forEach { close($0) } }
        let null = open("/dev/null", O_WRONLY | O_CLOEXEC)
        guard null >= 0 else { throw POSIXError(.EIO) }
        defer { close(null) }

        let session = AttachSession(socket: fds[0], tty: false, stdin: .null, output: null, errorOutput: null)
        let done = expectation(description: "idle session exited")
        var status: Int32 = -1
        Thread.detachNewThread {
            status = session.run()
            done.fulfill()
        }

        // Stay completely idle for 220ms; a 50Hz loop would wake ~11 times.
        usleep(220_000)
        XCTAssertTrue(IO.writeAll(fds[1], exit(0).encoded()))
        shutdown(fds[1], SHUT_WR)

        wait(for: [done], timeout: 5)
        XCTAssertEqual(status, 0)
        XCTAssertLessThanOrEqual(session.pollIterations, 3,
                                 "Idle session polled \(session.pollIterations) times instead of sleeping")
    }

    func testSessionSignalsSelfPipeWakesPollOnRealSignalAndDrainsOnTake() throws {
        let signals = SessionSignals()
        defer { signals.close() }
        XCTAssertGreaterThanOrEqual(signals.wakeFD, 0)

        var idlePoll = pollfd(fd: signals.wakeFD, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&idlePoll, 1, 0), 0)

        let watches = signals.watch(resize: true)
        defer { watches.forEach { $0.stop() } }

        let started = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(kill(getpid(), SIGWINCH), 0)

        var wakePoll = pollfd(fd: signals.wakeFD, events: Int16(POLLIN), revents: 0)
        let rc = poll(&wakePoll, 1, 1000)
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        XCTAssertEqual(rc, 1)
        XCTAssertNotEqual(wakePoll.revents & Int16(POLLIN), 0)
        XCTAssertLessThan(elapsed, 200_000_000)

        let taken = signals.take()
        XCTAssertGreaterThanOrEqual(taken[SIGWINCH] ?? 0, 1)

        var afterPoll = pollfd(fd: signals.wakeFD, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&afterPoll, 1, 0), 0)
    }

    func testAttachSessionWakesImmediatelyOnSignalWhileIdle() throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.ENOTSOCK) }
        defer { fds.forEach { close($0) } }
        let null = open("/dev/null", O_WRONLY | O_CLOEXEC)
        guard null >= 0 else { throw POSIXError(.EIO) }
        defer { close(null) }

        let session = AttachSession(socket: fds[0], tty: false, stdin: .null, output: null, errorOutput: null)
        let done = expectation(description: "signalled session exited")
        var status: Int32 = -1
        Thread.detachNewThread {
            status = session.run()
            done.fulfill()
        }

        // Let the session park inside poll(-1).
        usleep(120_000)
        let started = DispatchTime.now().uptimeNanoseconds
        session.signals.deliver(SIGTERM)

        // Peer should receive the forwarded SIGTERM frame immediately via self-pipe wakeup.
        var peerPoll = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&peerPoll, 1, 1000), 1)
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        XCTAssertLessThan(elapsed, 250_000_000)

        var header = [UInt8](repeating: 0, count: 5)
        XCTAssertEqual(Darwin.read(fds[1], &header, 5), 5)
        XCTAssertEqual(PTYFrame.Kind(rawValue: header[0]), .signal)
        let payloadLen = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        var payload = [UInt8](repeating: 0, count: payloadLen)
        if payloadLen > 0 {
            XCTAssertEqual(Darwin.read(fds[1], &payload, payloadLen), payloadLen)
        }
        XCTAssertTrue(String(decoding: payload, as: UTF8.self).contains("TERM"))

        XCTAssertTrue(IO.writeAll(fds[1], exit(0).encoded()))
        shutdown(fds[1], SHUT_WR)

        wait(for: [done], timeout: 5)
        XCTAssertEqual(status, 0)
        XCTAssertLessThanOrEqual(session.pollIterations, 5)
    }

    private func exit(_ code: Int) -> PTYFrame { PTYFrame(.exit, Data("{\"code\":\(code)}".utf8)) }

    private func error() -> PTYFrame {
        PTYFrame(.error, Data(#"{"code":"output_incomplete","message":"fixture output incomplete","exit_code":0}"#.utf8))
    }

    private func drive(_ frames: [PTYFrame], output: Int32? = nil, error: Int32? = nil,
                       limits: AttachSession.Limits = .init(outputBytes: 4096, noProgress: 0.08, errorFlush: 0.06)) throws -> Int32 {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.ENOTSOCK) }
        defer { fds.forEach { close($0) } }
        let null = open("/dev/null", O_WRONLY | O_CLOEXEC)
        guard null >= 0 else { throw POSIXError(.EIO) }
        defer { close(null) }
        let socket = fds[0], peer = fds[1]
        var bufferSize: Int32 = 128 * 1024
        XCTAssertEqual(setsockopt(peer, SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size)), 0)
        XCTAssertTrue(IO.writeAll(peer, frames.reduce(into: Data()) { $0.append($1.encoded()) }))
        shutdown(peer, SHUT_WR)
        let flags = fcntl(output ?? null, F_GETFL) & O_NONBLOCK
        let session = AttachSession(socket: socket, tty: false, stdin: .null, output: output ?? null,
                                    errorOutput: error ?? null, limits: limits)
        let status = session.run()
        XCTAssertEqual(fcntl(output ?? null, F_GETFL) & O_NONBLOCK, flags)
        return status
    }

    private func withFullPipe(_ work: (Int32) throws -> Void) throws {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw POSIXError(.EIO) }
        defer { fds.forEach { close($0) } }
        let writeFD = fds[1]
        let flags = fcntl(writeFD, F_GETFL)
        XCTAssertEqual(fcntl(writeFD, F_SETFL, flags | O_NONBLOCK), 0)
        let fill = [UInt8](repeating: 42, count: 4096)
        var count = 0
        while count < 4 * (1 << 20) {
            let n = fill.withUnsafeBytes { Darwin.write(writeFD, $0.baseAddress, $0.count) }
            if n < 0 && errno == EAGAIN { break }
            guard n > 0 else { throw POSIXError(.EIO) }
            count += n
        }
        XCTAssertGreaterThan(count, 0)
        XCTAssertLessThan(count, 4 * (1 << 20))
        XCTAssertEqual(fcntl(writeFD, F_SETFL, flags), 0)
        try work(writeFD)
    }
}

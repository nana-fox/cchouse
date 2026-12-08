import CCHCLI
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

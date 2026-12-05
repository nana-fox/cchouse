import CCHCore
import Darwin
import XCTest
@testable import CCHouseKit

/// Real socketpair; the test plays the guest PTY server on the peer end (#121).
@MainActor
final class GuestExecTests: XCTestCase {
    private func pair() -> (Int32, Int32) {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        var one: Int32 = 1
        for f in fds { setsockopt(f, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) }
        return (fds[0], fds[1])
    }

    private func sockInt(_ fd: Int32, _ option: Int32) -> Int {
        var n: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(fd, SOL_SOCKET, option, &n, &len)
        return Int(n)
    }

    /// Reads whatever arrives on `fd` within `seconds`.
    private func drain(_ fd: Int32, for seconds: TimeInterval) -> Int {
        let flags = fcntl(fd, F_GETFL); _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var total = 0, buf = [UInt8](repeating: 0, count: 65536)
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let n = recv(fd, &buf, buf.count, 0)
            if n > 0 { total += n } else { usleep(5000) }
        }
        return total
    }

    /// The OPEN frame write is blocked on a guest that never reads; cancel must stop and drain it
    /// before the fd is released, so no byte of it can land on a reused fd number afterwards.
    func testCancelDrainsInFlightOpenWriteBeforeReleasingFd() {
        let (a, b) = pair()
        defer { close(a); close(b) }
        let exec = GuestExec()
        var outcome: Result<Int, Error>?
        exec.begin(timeout: 30) { outcome = $0 }
        var releases = 0
        var bufferedAtRelease = 0
        let big = String(repeating: "x", count: 2 << 20) // far beyond the socket buffer
        exec.attach(fd: a, cmd: ["/bin/true", big]) {
            releases += 1
            bufferedAtRelease = self.sockInt(b, SO_NREAD) + self.sockInt(a, SO_NWRITE)
        }
        // Let the OPEN write start and block on the full buffer.
        var ready = pollfd(fd: b, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&ready, 1, 2000), 1)
        usleep(200_000)

        let t0 = Date()
        exec.cancel()
        XCTAssertLessThan(Date().timeIntervalSince(t0), 2, "cancel must not stall the main actor")
        XCTAssertEqual(releases, 1)
        guard case .failure(let err)? = outcome else { return XCTFail("cancel did not report") }
        XCTAssertTrue(err is CancellationError)

        // Once the guest reads, only bytes already in flight at release may arrive; a writer that
        // is still running would keep pushing the 2 MiB frame into this (or a reused) fd.
        let received = drain(b, for: 0.5)
        XCTAssertLessThanOrEqual(received, bufferedAtRelease, "write continued after the fd was released")
    }

    func testReportsExitCodeAndReleasesOnce() throws {
        let (a, b) = pair()
        defer { close(a); close(b) }
        let exec = GuestExec()
        let reported = expectation(description: "exit reported")
        var outcome: Result<Int, Error>?
        exec.begin(timeout: 30) { outcome = $0; reported.fulfill() }
        var releases = 0
        exec.attach(fd: a, cmd: ["/bin/echo", "hi"]) { releases += 1 }

        let want = PTYFrame.open(cols: 200, rows: 50, cwd: nil, cmd: ["/bin/echo", "hi"]).encoded()
        var got = Data(), buf = [UInt8](repeating: 0, count: 4096)
        while got.count < want.count {
            let n = recv(b, &buf, buf.count, 0)
            if n <= 0 { break }
            got.append(buf, count: n)
        }
        XCTAssertEqual(got, want)

        let exit = PTYFrame(.data, Data("hi\r\n".utf8)).encoded() + PTYFrame(.exit, Data("{\"code\":3}".utf8)).encoded()
        _ = exit.withUnsafeBytes { send(b, $0.baseAddress, $0.count, 0) }
        wait(for: [reported], timeout: 5)
        XCTAssertEqual(try XCTUnwrap(outcome).get(), 3)
        XCTAssertEqual(releases, 1)
        exec.cancel() // already reported: no second release or callback
        XCTAssertEqual(releases, 1)
    }

    func testWriteFailureReportsSendError() {
        let (a, b) = pair()
        defer { close(a) }
        close(b)
        let exec = GuestExec()
        let reported = expectation(description: "failure reported")
        var outcome: Result<Int, Error>?
        exec.begin(timeout: 30) { outcome = $0; reported.fulfill() }
        exec.attach(fd: a, cmd: ["/bin/true"]) {}
        wait(for: [reported], timeout: 5)
        guard case .failure(let err)? = outcome else { return XCTFail("expected failure") }
        // Either the send fails first or EOF is seen first; both are reported, never a success.
        let message = String(describing: err)
        XCTAssertTrue(["无法向账号环境发送命令", "账号环境命令连接中断"].contains(message), message)
    }
}

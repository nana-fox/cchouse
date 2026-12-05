import CCHCLI
import CCHCore
import Darwin
import XCTest

final class ControlSocketTests: XCTestCase {
    func testMissingSocketDoesNotHidePermissionDenied() throws {
        guard geteuid() != 0 else { throw XCTSkip("Root bypasses directory search permissions") }
        try withSocketRoot { root in
            let blocked = root.appendingPathComponent("blocked")
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
            XCTAssertEqual(chmod(blocked.path, 0), 0)
            defer { chmod(blocked.path, 0o700) }
            let denied = blocked.appendingPathComponent("control.sock").path
            let missing = root.appendingPathComponent("missing.sock").path
            XCTAssertThrowsError(try ControlConnection.open(candidates: [denied, missing])) { error in
                guard case ClientError.io(let message) = error else { return XCTFail("Expected EACCES, got \(error)") }
                XCTAssertTrue(message.contains(String(cString: strerror(EACCES))), message)
            }
        }
    }

    func testMissingSocketDoesNotHideConnectionRefused() throws {
        try withSocketRoot { root in
            let refused = root.appendingPathComponent("refused.sock").path
            close(try bindSocket(refused))
            let missing = root.appendingPathComponent("missing.sock").path
            XCTAssertThrowsError(try ControlConnection.open(candidates: [refused, missing])) { error in
                guard case ClientError.io(let message) = error else { return XCTFail("Expected ECONNREFUSED, got \(error)") }
                XCTAssertTrue(message.contains(String(cString: strerror(ECONNREFUSED))), message)
            }
            XCTAssertThrowsError(try ControlConnection.open(candidates: [missing])) { error in
                guard case ClientError.notRunning = error else { return XCTFail("Expected notRunning, got \(error)") }
            }
        }
    }

    func testMissingSocketDoesNotHidePeerMismatch() throws {
        try withSocketRoot { root in
            let wrongPeer = root.appendingPathComponent("peer.sock").path
            let listener = try bindSocket(wrongPeer)
            defer { close(listener) }
            XCTAssertEqual(listen(listener, 1), 0)
            let missing = root.appendingPathComponent("missing.sock").path
            XCTAssertThrowsError(try ControlConnection.open(candidates: [wrongPeer, missing], expectedPeerPID: getpid() + 1)) { error in
                guard case ClientError.io(let message) = error else { return XCTFail("Expected peer mismatch, got \(error)") }
                XCTAssertEqual(message, "control.sock does not belong to the candidate App")
            }
        }
    }

    func testAttachForwardsPipedEOFToGuestPTY() throws {
        try withSocketRoot { root in
            let paths = CCHPaths(root: root)
            try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: true)
            let listener = try bindSocket(paths.controlSocket.path)
            defer { close(listener) }
            XCTAssertEqual(listen(listener, 1), 0)

            let process = Process()
            process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cch")
            process.arguments = ["fixture", "--", "cat"]
            process.currentDirectoryURL = root
            process.environment = ["CCHOUSE_HOME": root.path, "CCH_EXPECT_APP_PID": String(getpid())]
            let pipe = Pipe()
            process.standardInput = pipe
            let input = Data("last line without newline".utf8)
            try pipe.fileHandleForWriting.write(contentsOf: input)
            try pipe.fileHandleForWriting.close()
            let exited = XCTestExpectation(description: "cch exits after receiving the guest exit frame")
            process.terminationHandler = { _ in exited.fulfill() }
            try process.run()
            defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }

            var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 5_000) == 1, (ready.revents & Int16(POLLIN)) != 0 else {
                return XCTFail("cch did not connect to the test control socket")
            }
            let peer = accept(listener, nil, nil)
            guard peer >= 0 else { return XCTFail("accept failed") }
            defer { close(peer) }
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            var one: Int32 = 1
            XCTAssertEqual(setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)), 0)
            XCTAssertEqual(setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)), 0)

            var request = Data()
            while let byte = IO.read(peer, max: 1), byte != Data([0x0A]) { request.append(byte) }
            guard case .attach(let account, _, _, _, let exec, _) = try ControlRequest.parse(request).get() else {
                return XCTFail("Expected attach request")
            }
            XCTAssertEqual(account.rawValue, "fixture")
            XCTAssertEqual(exec, ["cat"])
            XCTAssertTrue(IO.writeAll(peer, ControlResponse.ok([:])))

            var decoder = PTYFrameDecoder()
            var received = Data()
            while received.count < input.count + 2, let chunk = IO.read(peer) {
                for frame in try decoder.feed(chunk) {
                    XCTAssertEqual(frame.kind, .data)
                    received.append(frame.payload)
                }
            }
            XCTAssertEqual(received, input + Data([0x04, 0x04]), "PTY DATA bytes: \(Array(received))")
            XCTAssertTrue(IO.writeAll(peer, PTYFrame(.exit, Data("{\"code\":7}".utf8)).encoded()))
            wait(for: [exited], timeout: 5)
            if !process.isRunning { XCTAssertEqual(process.terminationStatus, 7) }
        }
    }

    private func withSocketRoot(_ test: (URL) throws -> Void) throws {
        // Keep the entire fixture path under sockaddr_un.sun_path's limit on macOS.
        let root = URL(fileURLWithPath: "/tmp/cch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try test(root)
    }

    private func bindSocket(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.ENOTSOCK) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let error = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(fd)
            throw POSIXError(error)
        }
        return fd
    }
}

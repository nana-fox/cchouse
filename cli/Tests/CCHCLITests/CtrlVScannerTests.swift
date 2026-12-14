@testable import CCHCLI
import CCHCore
import Darwin
import XCTest

final class CtrlVScannerTests: XCTestCase {
    func testCtrlVEncodingsSplitAtEveryByte() {
        for sequence in ["\u{16}", "\u{1b}[118;5u", "\u{1b}[118;5:1u", "\u{1b}[118;5:2u",
                         "\u{1b}[118:86;5u", "\u{1b}[118::118;5:1u", "\u{1b}[27;5;118~"] {
            var scanner = CtrlVScanner()
            var forwarded = Data()
            var gestures: [Data] = []
            for byte in ("before" + sequence + "after").utf8 {
                var input = Data([byte])
                if let gesture = scanner.scan(&input, forwarding: &forwarded) { gestures.append(gesture) }
                XCTAssertTrue(input.isEmpty)
            }
            XCTAssertEqual(gestures, [Data(sequence.utf8)])
            XCTAssertEqual(forwarded, Data("beforeafter".utf8))
        }
    }

    func testKeyReleaseAndEscapeForwardUnchanged() {
        var scanner = CtrlVScanner()
        let bytes = Data("\u{1b}[118;5:3u\u{1b}".utf8)
        var input = bytes
        var output = Data()
        XCTAssertNil(scanner.scan(&input, forwarding: &output))
        XCTAssertTrue(scanner.hasPartialEscape)
        scanner.flushEscape(forwarding: &output)
        XCTAssertFalse(scanner.hasPartialEscape)
        XCTAssertEqual(output, bytes)
    }

    func testBracketedPasteNeverLooksLikeAKeyEvenAcrossEscapeDeadline() {
        let chunks = ["before\u{1b}", "[20", "0~\u{16}\u{1b}[118;5u\u{1b}[27;5;118~\u{1b}", "[201", "~after"]
        var scanner = CtrlVScanner()
        var forwarded = Data()
        for chunk in chunks {
            var input = Data(chunk.utf8)
            XCTAssertNil(scanner.scan(&input, forwarding: &forwarded))
            scanner.flushEscape(forwarding: &forwarded)
        }
        XCTAssertEqual(forwarded, Data(chunks.joined().utf8))
        var next = Data([0x16])
        XCTAssertEqual(scanner.scan(&next, forwarding: &forwarded), Data([0x16]))
    }

    func testAttachHoldsInputWhileGuestOutputFlowsAndAppliesDisposition() throws {
        for disposition in [ClipboardPasteResult.ready(notice: nil), .passthrough, .cancelled(notice: nil)] {
            let input = Pipe(), output = Pipe()
            let null = open("/dev/null", O_WRONLY | O_CLOEXEC)
            guard null >= 0 else { throw POSIXError(.EIO) }
            defer { close(null) }
            var sockets: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.ENOTSOCK) }
            let peer = sockets[1]
            defer { sockets.forEach { close($0) } }
            let requestStarted = DispatchSemaphore(value: 0), resolve = DispatchSemaphore(value: 0)
            let driver = AttachSession(socket: sockets[0], tty: true, stdin: nil,
                                       input: input.fileHandleForReading.fileDescriptor,
                                       output: output.fileHandleForWriting.fileDescriptor, errorOutput: null,
                                       pasteHandler: {
                requestStarted.signal()
                _ = resolve.wait(timeout: .now() + 3)
                return disposition
            })
            let exited = XCTestExpectation(description: "attach session exits")
            DispatchQueue.global().async {
                XCTAssertEqual(driver.run(), 0)
                exited.fulfill()
            }
            defer {
                resolve.signal()
                shutdown(peer, SHUT_RDWR)
                wait(for: [exited], timeout: 3)
            }

            let window = PTYFrame(.window, Data(#"{"bytes":1024}"#.utf8))
            XCTAssertTrue(IO.writeAll(peer, window.encoded()))
            let inputFD = input.fileHandleForWriting.fileDescriptor
            XCTAssertTrue(IO.writeAll(inputFD, Data("before\u{16}after".utf8)))
            XCTAssertEqual(requestStarted.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(try readPayload(6, from: peer), Data("before".utf8))
            XCTAssertTrue(IO.writeAll(inputFD, Data("later".utf8)))

            XCTAssertTrue(IO.writeAll(peer, window.encoded() + PTYFrame.data(Data("live".utf8)).encoded()))
            let outputFD = output.fileHandleForReading.fileDescriptor
            XCTAssertEqual(try readAvailable(outputFD, max: 4), Data("live".utf8))
            var waiting = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
            XCTAssertEqual(poll(&waiting, 1, 50), 0)
            XCTAssertEqual(kill(getpid(), SIGINT), 0)
            var signals = PTYFrameDecoder()
            var signalFrames: [PTYFrame] = []
            while signalFrames.isEmpty { signalFrames = try signals.feed(readAvailable(peer, max: 1024)) }
            XCTAssertEqual(signalFrames, [PTYFrame.Signal.interrupt.frame()])

            resolve.signal()
            let tail = Data((disposition == .cancelled(notice: nil) ? "afterlater" : "\u{16}afterlater").utf8)
            XCTAssertEqual(try readPayload(tail.count, from: peer), tail)
            XCTAssertTrue(IO.writeAll(peer, PTYFrame(.exit, Data(#"{"code":0}"#.utf8)).encoded()))
        }
    }

    func testDirectPasteWritesConciseNoticeToTTYErrorOutputAndForwardsCtrlV() throws {
        let input = Pipe(), output = Pipe()
        var master: Int32 = -1, slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw POSIXError(.EIO) }
        defer { close(master); close(slave) }
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.ENOTSOCK) }
        let peer = sockets[1]
        defer { sockets.forEach { close($0) } }
        let notice = "已将剪贴板图片粘贴到「Example」"
        let driver = AttachSession(socket: sockets[0], tty: true, stdin: nil,
                                   input: input.fileHandleForReading.fileDescriptor,
                                   output: output.fileHandleForWriting.fileDescriptor, errorOutput: slave,
                                   pasteHandler: { .ready(notice: notice) })
        let exited = XCTestExpectation(description: "attach session exits")
        DispatchQueue.global().async {
            XCTAssertEqual(driver.run(), 0)
            exited.fulfill()
        }
        defer {
            shutdown(peer, SHUT_RDWR)
            wait(for: [exited], timeout: 3)
        }

        let window = PTYFrame(.window, Data(#"{"bytes":1024}"#.utf8))
        XCTAssertTrue(IO.writeAll(peer, window.encoded()))
        XCTAssertTrue(IO.writeAll(input.fileHandleForWriting.fileDescriptor, Data("a\u{16}b".utf8)))
        XCTAssertEqual(try readPayload(3, from: peer), Data("a\u{16}b".utf8))
        let stderrText = String(decoding: try readAvailable(master, max: 1024), as: UTF8.self)
        XCTAssertTrue(stderrText.contains(notice), stderrText)
        XCTAssertTrue(IO.writeAll(peer, PTYFrame(.exit, Data(#"{"code":0}"#.utf8)).encoded()))
    }

    func testCancelledPasteWritesNoticeToTTYErrorOutputAndDropsCtrlV() throws {
        let input = Pipe(), output = Pipe()
        var master: Int32 = -1, slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw POSIXError(.EIO) }
        defer { close(master); close(slave) }
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.ENOTSOCK) }
        let peer = sockets[1]
        defer { sockets.forEach { close($0) } }
        let refusal = "当前账号状态暂不支持粘贴图片"
        let driver = AttachSession(socket: sockets[0], tty: true, stdin: nil,
                                   input: input.fileHandleForReading.fileDescriptor,
                                   output: output.fileHandleForWriting.fileDescriptor, errorOutput: slave,
                                   pasteHandler: { .cancelled(notice: refusal) })
        let exited = XCTestExpectation(description: "attach session exits")
        DispatchQueue.global().async {
            XCTAssertEqual(driver.run(), 0)
            exited.fulfill()
        }
        defer {
            shutdown(peer, SHUT_RDWR)
            wait(for: [exited], timeout: 3)
        }

        let window = PTYFrame(.window, Data(#"{"bytes":1024}"#.utf8))
        XCTAssertTrue(IO.writeAll(peer, window.encoded()))
        XCTAssertTrue(IO.writeAll(input.fileHandleForWriting.fileDescriptor, Data("a\u{16}b".utf8)))
        XCTAssertEqual(try readPayload(2, from: peer), Data("ab".utf8))
        let stderrText = String(decoding: try readAvailable(master, max: 1024), as: UTF8.self)
        XCTAssertTrue(stderrText.contains(refusal), stderrText)
        XCTAssertTrue(IO.writeAll(peer, PTYFrame(.exit, Data(#"{"code":0}"#.utf8)).encoded()))
    }

    private func readPayload(_ count: Int, from peer: Int32) throws -> Data {
        var decoder = PTYFrameDecoder(), bytes = Data()
        while bytes.count < count {
            for frame in try decoder.feed(readAvailable(peer, max: 1024)) {
                XCTAssertEqual(frame.kind, .data)
                bytes.append(frame.payload)
            }
        }
        return bytes
    }

    private func readAvailable(_ fd: Int32, max: Int) throws -> Data {
        var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 2000) == 1, let bytes = IO.read(fd, max: max) else { throw POSIXError(.ETIMEDOUT) }
        return bytes
    }
}

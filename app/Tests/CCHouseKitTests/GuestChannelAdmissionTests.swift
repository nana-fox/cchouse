import AppKit
import CCHCore
import Darwin
import XCTest
@testable import CCHouseKit

@MainActor
final class GuestChannelAdmissionTests: XCTestCase {
    func testUpgradeDropsQueuedInteractionWithoutCuttingStartedFrame() throws {
        try checkTakeover(upgrade: true)
    }

    func testQuitDropsQueuedInteractionWithoutCuttingStartedFrame() throws {
        try checkTakeover(upgrade: false)
    }

    private func checkTakeover(upgrade: Bool) throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-guest-admission-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID("input"))
        let config = AccountConfig(id: id, displayName: "Input", macAddress: "02:11:22:33:44:55", cpus: 2,
                                   memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        try store.save(config)
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail("socketpair failed") }
        defer { close(fds[0]); close(fds[1]) }
        var bufferSize: Int32 = 4096
        XCTAssertEqual(setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size)), 0)
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        defer { writer.cancelAndDrain() }
        let guest = GuestChannel(writer: writer)
        let rt = AccountRuntime(config: config, store: store, guest: guest)
        let started = GuestProtocol.Request.clipboardSet(String(repeating: "a", count: 512 * 1024))
        guest.send(started)
        var ready = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 2000) == 1 else { return XCTFail("First frame did not start") }
        var clipboardRetry: (model: AppModel, context: ClipboardPolicy.Context, dropped: XCTestExpectation)?
        defer { clipboardRetry?.model.shutdownControl() }
        var drained: XCTestExpectation?
        if upgrade {
            _ = NSApplication.shared
            let model = try AppModel(paths: store.paths)
            let context = ClipboardPolicy.Context(syncEnabled: true, appActive: true, windowKey: true,
                                                  isSelectedAccount: true, browserVisible: true)
            let dropped = expectation(description: "Dropped clipboard push completed")
            model.sendHostClipboard(to: rt, context: context, changeCount: 1, text: { "queued clipboard" }) {
                dropped.fulfill()
            }
            clipboardRetry = (model, context, dropped)
            let permit = try XCTUnwrap(rt.beginOperation(.upgrade))
            let finished = expectation(description: "Upgrade continues after the started frame")
            drained = finished
            var continued = false
            rt.upgradeEnsureRunning { error in
                XCTAssertNotNil(error, "The fixture cancels the upgrade before starting a VM")
                continued = true
                finished.fulfill()
            }
            let mainTurn = expectation(description: "Main queue runs while the writer is blocked")
            DispatchQueue.main.async {
                XCTAssertFalse(continued)
                mainTurn.fulfill()
            }
            wait(for: [mainTurn], timeout: 2)
            rt.finishOperation(permit) // Reopening admission must not revive the queued frame.
        } else {
            guest.send(.pasteText("queued ordinary input"))
            rt.closeAdmission()
            guest.send(.pasteText("new ordinary input")) { result in
                if case .success = result { XCTFail("Quit admitted a new interaction") }
            }
        }
        guest.send(.ping)

        let first = try started.line(id: "1")
        let last = try GuestProtocol.Request.ping.line(id: "3")
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while !received.suffix(last.count).elementsEqual(last) {
            guard poll(&ready, 1, 2000) == 1 else { return XCTFail("Guest channel did not finish writing") }
            let count = read(fds[1], &buffer, buffer.count)
            guard count > 0 else { return XCTFail("Guest channel closed before the last frame") }
            received.append(buffer, count: count)
        }
        XCTAssertTrue(received == first + last, "The started frame and system traffic are complete, with queued input dropped")
        if let drained { wait(for: [drained], timeout: 2) }
        if let retry = clipboardRetry {
            wait(for: [retry.dropped], timeout: 2)
            retry.model.sendHostClipboard(to: rt, context: retry.context, changeCount: 1,
                                          text: { "queued clipboard" }, completion: nil)
            let expected = try GuestProtocol.Request.clipboardSet("queued clipboard").line(id: "4")
            var resend = Data()
            while resend.count < expected.count {
                guard poll(&ready, 1, 2000) == 1 else { return XCTFail("Unchanged clipboard was not resent after upgrade") }
                let count = read(fds[1], &buffer, buffer.count)
                guard count > 0 else { return XCTFail("Guest channel closed before clipboard retry") }
                resend.append(buffer, count: count)
            }
            XCTAssertEqual(resend, expected)
        }
    }
}

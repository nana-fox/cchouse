import AppKit
import CCHCore
import Darwin
import XCTest
@testable import CCHouseKit

/// Host → guest clipboard pushes as ⌘V sees them (Codex P2 on #160).
@MainActor
final class HostClipboardPushTests: XCTestCase {
    /// A push for this pasteboard state started earlier (becoming first responder, the sync timer) and guestd has not
    /// answered it yet: ⌘V must wait for that clipboard_set instead of pasting the guest's old clipboard.
    func testPasteWaitsForAnUnansweredPushOfTheSamePasteboardState() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("fixture host text", forType: .string))

        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-push-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try AppModel(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        defer { model.shutdownControl() }
        let config = AccountConfig(id: try XCTUnwrap(AccountID("push")), displayName: "Push",
                                   macAddress: "02:11:22:33:44:57", cpus: 2, memoryMiB: 2048,
                                   network: .offline, proxy: nil, machineIdB64: "AAAA")
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail("socketpair failed") }
        defer { close(fds[0]); close(fds[1]) }
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        defer { writer.cancelAndDrain() }
        let runtime = AccountRuntime(config: config, store: model.store, guest: GuestChannel(writer: writer))
        let context = ClipboardPolicy.Context(syncEnabled: true, appActive: true, windowKey: true,
                                              isSelectedAccount: true, browserVisible: true)

        model.sendHostClipboard(to: runtime, context: context, pasteboard: pasteboard, completion: nil) // focus push
        var pasted = 0
        model.sendHostClipboard(to: runtime, context: context, pasteboard: pasteboard) { pasted += 1 } // ⌘V
        XCTAssertEqual(pasted, 0, "⌘V waits for the clipboard_set already on its way")

        let line = try readLine(fds[1])
        XCTAssertEqual(line["op"] as? String, "clipboard_set")
        let reply = try JSONSerialization.data(withJSONObject: ["id": line["id"] as? String ?? "", "ok": true])
        runtime.guest.handle(reply)
        XCTAssertEqual(pasted, 1)

        // Nothing in flight any more: the same state answers ⌘V at once.
        model.sendHostClipboard(to: runtime, context: context, pasteboard: pasteboard) { pasted += 1 }
        XCTAssertEqual(pasted, 2)
    }

    private func readLine(_ fd: Int32) throws -> [String: Any] {
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while !received.contains(0x0A) {
            guard poll(&ready, 1, 2000) == 1 else { break } // fails below: no complete line
            let n = read(fd, &buffer, buffer.count)
            guard n > 0 else { break }
            received.append(contentsOf: buffer.prefix(n))
        }
        let line = received.prefix { $0 != 0x0A }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
    }
}

import AppKit
import CCHCore
import Darwin
import XCTest
@testable import CCHouseKit

@MainActor
final class BackupPassphraseClipboardTests: XCTestCase {
    private let backupMarker = NSPasteboard.PasteboardType("com.cchouse.backup-passphrase")
    private let concealedMarker = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    func testCopyWritesPlainTextAndMarkersOnTheSameItem() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let text = "fixture backup passphrase"
        XCTAssertTrue(BackupPassphraseClipboard.copy(text, to: pasteboard))
        let item = try XCTUnwrap(pasteboard.pasteboardItems?.first)
        XCTAssertEqual(pasteboard.pasteboardItems?.count, 1)
        XCTAssertEqual(pasteboard.string(forType: .string), text)
        XCTAssertTrue(item.types.contains(backupMarker))
        XCTAssertTrue(item.types.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")))
    }

    func testPrivateBackupMarkerSkipsClipboardSet() throws {
        let backup = makeItem("fixture backup passphrase", marker: backupMarker)
        try assertClipboardPush([backup], sends: nil)
    }

    func testConcealedPasswordStillSendsClipboardSet() throws {
        let password = "fixture password manager text"
        try assertClipboardPush([makeItem(password, marker: concealedMarker)], sends: password)
    }

    func testPrivateMarkerSkipsOnlyItsOwnItem() throws {
        let backup = makeItem("fixture backup passphrase", marker: backupMarker)
        let password = "fixture password manager text"
        try assertClipboardPush([backup, makeItem(password, marker: concealedMarker)], sends: password)
    }

    private func makeItem(_ text: String, marker: NSPasteboard.PasteboardType) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setString(text, forType: .string))
        XCTAssertTrue(item.setData(Data(), forType: marker))
        return item
    }

    private func assertClipboardPush(_ items: [NSPasteboardItem], sends text: String?,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects(items), file: file, line: line)

        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-clip-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try AppModel(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        defer { model.shutdownControl() }
        let config = AccountConfig(id: try XCTUnwrap(AccountID("clip")), displayName: "Clipboard",
                                   macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 2048,
                                   network: .offline, proxy: nil, machineIdB64: "AAAA")
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            return XCTFail("socketpair failed", file: file, line: line)
        }
        defer { close(fds[0]); close(fds[1]) }
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        defer { writer.cancelAndDrain() }
        let runtime = AccountRuntime(config: config, store: model.store, guest: GuestChannel(writer: writer))
        let context = ClipboardPolicy.Context(syncEnabled: true, appActive: true, windowKey: true,
                                              isSelectedAccount: true, browserVisible: true)
        model.sendHostClipboard(to: runtime, context: context, pasteboard: pasteboard, completion: nil)

        // The ping marks the end of the FIFO without relying on a timeout to detect absence.
        runtime.guest.send(.ping)
        let pingOnly = try GuestProtocol.Request.ping.line(id: "1")
        let pingAfterClipboard = try GuestProtocol.Request.ping.line(id: "2")
        var ready = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while !received.suffix(pingOnly.count).elementsEqual(pingOnly) &&
              !received.suffix(pingAfterClipboard.count).elementsEqual(pingAfterClipboard) {
            guard poll(&ready, 1, 2000) == 1 else {
                return XCTFail("Guest channel did not send the ping", file: file, line: line)
            }
            let count = read(fds[1], &buffer, buffer.count)
            guard count > 0 else { return XCTFail("Guest channel closed early", file: file, line: line) }
            received.append(contentsOf: buffer.prefix(count))
        }
        let expected = try text.map { try GuestProtocol.Request.clipboardSet($0).line(id: "1") + pingAfterClipboard }
            ?? pingOnly
        XCTAssertEqual(String(decoding: received, as: UTF8.self), String(decoding: expected, as: UTF8.self),
                       file: file, line: line)
    }
}

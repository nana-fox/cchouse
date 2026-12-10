import AppKit
import CCHCore
import XCTest
@testable import CCHouseKit

/// #235 / #236: the 「终端」 directory menu names projects by their Mac folder and follows the
/// overview's availability, so a moved project can't be entered and look like the current directory.
@MainActor
final class TerminalFolderMenuTests: XCTestCase {
    private var root: URL!
    private var model: AppModel!

    override func tearDown() {
        model?.selected?.terminal.close()
        model?.shutdownControl()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// Account with one shared folder per `(Mac folder relative to root, guest alias)`.
    private func prepare(_ folders: [(host: String, alias: String)]) throws -> AccountRuntime {
        _ = NSApplication.shared
        // Short root under /tmp: control.sock must fit a unix socket path.
        root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch235-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        var config = AccountConfig(id: AccountID("menu")!, displayName: "示例账号", macAddress: "02:11:22:33:44:55",
                                   cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        config.sharedFolders = try folders.enumerated().map { i, f in
            let dir = root.appendingPathComponent("mac").appendingPathComponent(f.host)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return .init(id: "p\(i)", hostPath: dir.path, guestMount: "\(config.shareRoot)/\(f.alias)")
        }
        try store.save(config)
        model = try AppModel(paths: paths)
        return try XCTUnwrap(model.selected)
    }

    /// #236: same-length Chinese names, names with spaces and duplicate names all stay distinguishable,
    /// and each entry still leads to its own guest directory.
    func testMenuNamesProjectsByMacFolderAndKeepsTheirOwnGuestPaths() throws {
        let rt = try prepare([("项目 示例", "-----"), ("测试 样例", "------2"),
                              ("a/app", "app"), ("b/app", "app-2")])
        let entries = model.terminalProjects(in: rt)
        XCTAssertEqual(entries.map(\.name), ["项目 示例", "测试 样例", "app", "app"])
        XCTAssertEqual(entries.map(\.path), rt.config.sharedFolders.map(\.guestMount))
        XCTAssertEqual(Set(entries.map(\.path)).count, 4)
        XCTAssertTrue(entries.allSatisfy { $0.unavailable == nil })

        for entry in entries {
            XCTAssertTrue(model.openTerminalProject(entry.folder, in: rt))
            XCTAssertEqual(rt.terminal.cwd, entry.path)
        }
    }

    /// #235: a project moved away on the Mac is shown but can't be picked; restoring the path brings it back.
    func testMovedProjectIsUnavailableInTheMenuUntilItsPathReturns() throws {
        let rt = try prepare([("kept", "kept"), ("moved", "moved")])
        let moved = URL(fileURLWithPath: rt.config.sharedFolders[1].hostPath)
        let away = root.appendingPathComponent("elsewhere")
        try FileManager.default.moveItem(at: moved, to: away)

        var entries = model.terminalProjects(in: rt)
        XCTAssertNil(entries[0].unavailable)
        XCTAssertEqual(entries[1].unavailable, .missing)
        XCTAssertEqual(entries[1].unavailable?.label, "已不存在")

        try FileManager.default.moveItem(at: away, to: moved)
        entries = model.terminalProjects(in: rt)
        XCTAssertTrue(entries.allSatisfy { $0.unavailable == nil })
    }

    /// #235: the folder vanishes between opening the menu and clicking: say so, keep the previous directory.
    func testPickingAProjectThatVanishedKeepsTheCurrentDirectory() throws {
        let rt = try prepare([("kept", "kept"), ("moved", "moved")])
        let entries = model.terminalProjects(in: rt)
        XCTAssertTrue(model.openTerminalProject(entries[0].folder, in: rt))
        XCTAssertEqual(rt.terminal.cwd, entries[0].path)

        try FileManager.default.removeItem(atPath: entries[1].folder.hostPath)
        XCTAssertFalse(model.openTerminalProject(entries[1].folder, in: rt))
        XCTAssertEqual(rt.terminal.cwd, entries[0].path, "label must stay on the last valid directory")
        XCTAssertEqual(model.toast?.message, "「moved」已不存在，终端仍在原目录")
    }

    /// #235: a terminal reopened after the guest restarts does not start in a project that is gone.
    func testReopeningFallsBackToTheShareRootWhenTheProjectIsGone() throws {
        let rt = try prepare([("kept", "kept"), ("moved", "moved")])
        let gone = rt.config.sharedFolders[1]
        XCTAssertEqual(rt.terminal.availableCwd(gone.guestMount, in: rt), gone.guestMount)
        try FileManager.default.removeItem(atPath: gone.hostPath)
        XCTAssertEqual(rt.terminal.availableCwd(gone.guestMount, in: rt), rt.config.shareRoot)
        XCTAssertEqual(rt.terminal.availableCwd(rt.config.sharedFolders[0].guestMount, in: rt),
                       rt.config.sharedFolders[0].guestMount)
        XCTAssertNil(rt.terminal.availableCwd(nil, in: rt))
    }
}

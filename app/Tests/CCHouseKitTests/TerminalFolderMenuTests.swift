import AppKit
import CCHCore
import Darwin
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

    /// #235: missing when the guest booted, moved back while it runs: still not mounted this boot, so the
    /// menu keeps it unavailable and a reopened terminal lands in ~/share, not in a directory that isn't there.
    func testProjectMissingAtBootStaysUnavailableAfterItsPathReturnsMidRun() throws {
        let rt = try prepare([("kept", "kept"), ("moved", "moved")])
        let moved = rt.config.sharedFolders[1]
        rt.setMountedSharesForTests(["kept"]) // booted while `moved` was gone
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.hostPath), "path is back on the Mac")

        let entries = model.terminalProjects(in: rt)
        XCTAssertNil(entries[0].unavailable)
        XCTAssertEqual(entries[1].unavailable, .notMounted)
        XCTAssertEqual(entries[1].unavailable?.label, "未就绪")
        XCTAssertFalse(model.openTerminalProject(moved, in: rt))
        XCTAssertEqual(model.toast?.message, "「moved」未就绪，终端仍在原目录")
        XCTAssertEqual(rt.terminal.availableCwd(moved.guestMount, in: rt), rt.config.shareRoot)
        XCTAssertEqual(rt.terminal.availableCwd(entries[0].path, in: rt), entries[0].path)

        rt.setMountedSharesForTests(nil) // stopped: the overview judges by the Mac path again
        XCTAssertNil(model.terminalProjects(in: rt)[1].unavailable)
    }

    /// #235: the label follows the shell, not the click. A `cd` the guest refuses keeps the previous
    /// directory and says so; a confirmed one moves the label.
    func testLabelMovesOnlyWhenTheShellConfirmsTheDirectory() throws {
        let rt = try prepare([("kept", "kept"), ("moved", "moved")])
        let (kept, moved) = (rt.config.sharedFolders[0], rt.config.sharedFolders[1])
        let pty = try PTYPeer(rt.terminal, cwd: rt.config.shareRoot)
        _ = pty.frames(1) // open

        XCTAssertTrue(model.openTerminalProject(moved, in: rt))
        let cd = try XCTUnwrap(pty.frames(1).first)
        XCTAssertEqual(String(decoding: cd.payload, as: UTF8.self),
                       "cd '\(moved.guestMount)'; printf '\\033]7;%s\\007' \"$PWD\"\r")
        XCTAssertEqual(rt.terminal.cwd, rt.config.shareRoot, "nothing confirmed yet")

        pty.reportCwd(rt.config.shareRoot) // `cd` failed in the guest: still in ~/share
        XCTAssertTrue(spin { self.model.toast != nil })
        XCTAssertEqual(model.toast?.message, "无法进入「moved」，终端仍在原目录")
        XCTAssertEqual(rt.terminal.cwd, rt.config.shareRoot)

        XCTAssertTrue(model.openTerminalProject(kept, in: rt))
        _ = pty.frames(1)
        pty.reportCwd(kept.guestMount)
        XCTAssertTrue(spin { rt.terminal.cwd == kept.guestMount })

        // A directory report nobody asked for (any guest program can print one) moves nothing.
        pty.reportCwd(moved.guestMount)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(rt.terminal.cwd, kept.guestMount)
    }

    @discardableResult
    private func spin(_ timeout: TimeInterval = 3, until cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return cond()
    }

    /// Plays the guest PTY server on a socketpair adopted by the terminal session.
    @MainActor
    private final class PTYPeer {
        private let peer: Int32
        private var decoder = PTYFrameDecoder()

        init(_ session: TerminalSession, cwd: String) throws {
            var sv: [Int32] = [0, 0]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else { throw POSIXError(.EIO) }
            peer = sv[1]
            _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) | O_NONBLOCK)
            let fd = sv[0]
            session.cwd = cwd // as `ensureOpen` records it before adopting the connection
            session.adopt(fd: fd, owner: nil, release: { Darwin.close(fd) }, cwd: cwd)
        }

        func frames(_ count: Int) -> [PTYFrame] {
            var got: [PTYFrame] = []
            var buf = [UInt8](repeating: 0, count: 64 * 1024)
            let end = Date().addingTimeInterval(3)
            while got.count < count && Date() < end {
                let n = read(peer, &buf, buf.count)
                if n > 0 { got += (try? decoder.feed(Data(buf[0..<n]))) ?? []; continue }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return got
        }

        /// What the shell prints after the menu's `cd`: OSC 7 with its working directory.
        func reportCwd(_ path: String) {
            let d = PTYFrame(.data, Data("\u{1b}]7;\(path)\u{07}".utf8)).encoded()
            _ = d.withUnsafeBytes { write(peer, $0.baseAddress!, d.count) }
        }

        deinit { Darwin.close(peer) }
    }
}

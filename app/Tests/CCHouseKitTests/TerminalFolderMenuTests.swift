import AppKit
import CCHCore
import Darwin
import SwiftUI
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

    func testStatusTextStaysVisibleWhenTerminalAndAppUseOppositeThemes() throws {
        let rt = try prepare([])
        for palette in [TerminalPalette.dark, .light] {
            let chrome = TerminalChrome(palette: palette)
            let status = TerminalToolbarStatus(terminal: rt.terminal, externalSessions: 1, chrome: chrome)
                .padding(4)
                .background(chrome.canvas)
                .environment(\.colorScheme, palette.isDark ? .light : .dark)
            let renderer = ImageRenderer(content: status)
            renderer.scale = 2
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            func brightness(_ x: Int, _ y: Int) throws -> CGFloat {
                let color = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                return color.greenComponent
            }
            let background = try brightness(0, 0)
            var inkPixels = 0
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    let delta = try brightness(x, y) - background
                    if (palette.isDark ? delta : -delta) > 0.30 { inkPixels += 1 }
                }
            }
            XCTAssertGreaterThan(inkPixels, 40, "External session label should contrast with the terminal canvas")
        }
    }

    func testToolbarKeepsLongDirectoryBoundedAndOptionsReachable() throws {
        let rt = try prepare([])
        let chrome = TerminalChrome(palette: .light)
        func measure(_ path: String) -> CGSize {
            rt.terminal.cwd = path
            let view = TerminalDirectoryMenu(rt: rt, terminal: rt.terminal, chrome: chrome)
                .environmentObject(model!)
            return NSHostingView(rootView: view).fittingSize
        }
        let home = measure("~")
        XCTAssertGreaterThan(home.width, 36)
        XCTAssertLessThan(home.width, 120)
        for segment in ["项目资料", "project-directory"] {
            let long = measure("/home/claude/" + String(repeating: segment + "/", count: 24) + "src")
            XCTAssertGreaterThan(long.width, home.width)
            XCTAssertLessThanOrEqual(long.width, 300, "Keep room for status and options at minimum width")
            XCTAssertEqual(long.height, home.height, accuracy: 1, "Never wrap the directory in the toolbar")
        }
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
            XCTAssertEqual(model.openTerminalProject(entry.folder, in: rt), .opened)
            XCTAssertEqual(rt.terminal.cwd, entry.path)
        }
    }

    func testOverviewOpensAuthorizedDirectoryBeforeShowingTheTerminal() throws {
        let rt = try prepare([("one", "one"), ("two", "two")])
        rt.vmState = .running
        defer { rt.vmState = .stopped }
        rt.setMountedSharesForTests(["two"])
        let folders = rt.config.sharedFolders
        XCTAssertEqual(model.openOverviewProject(folders[0], in: rt), .refused)
        XCTAssertEqual(model.visibleTab, .overview)
        XCTAssertEqual(model.openOverviewProject(folders[1], in: rt), .opened)
        XCTAssertEqual(rt.terminal.cwd, folders[1].guestMount)
        XCTAssertEqual(model.visibleTab, .terminal)
    }

    func testOverviewProjectRemembersFolderUntilExplicitNewShell() throws {
        let rt = try prepare([("first", "first"), ("second", "second")])
        rt.vmState = .running
        defer { rt.vmState = .stopped }
        let target = rt.config.sharedFolders[1]
        rt.terminal.cwd = rt.config.sharedFolders[0].guestMount
        rt.terminal.recordConnectFailureForTests("refused")
        XCTAssertEqual(model.openOverviewProject(target, in: rt), .needsNewTerminal)
        XCTAssertEqual(model.visibleTab, .terminal)
        XCTAssertTrue(rt.terminal.needsExplicitNewSession)
        XCTAssertFalse(rt.terminal.connecting)
        rt.terminal.openNewShell()
        XCTAssertEqual(rt.terminal.cwd, target.guestMount)
    }

    func testOverviewProjectChecksCurrentAuthorizationAndDoesNotTypeIntoBusyTerminal() throws {
        let rt = try prepare([("a doc", "doc")])
        let current = rt.config.sharedFolders[0]
        var stale = current
        stale.hostPath += "-old"
        XCTAssertEqual(model.openOverviewProject(stale, in: rt), .refused)
        model.sheet = .preferences
        XCTAssertEqual(model.openOverviewProject(current, in: rt), .refused)
        model.sheet = nil
        let pty = try PTYPeer(rt.terminal, cwd: rt.config.shareRoot)
        _ = pty.frames(1)
        model.copyTerminalText = { _ in XCTFail("Must wait for an explicit copy"); return false }
        XCTAssertEqual(model.openOverviewProject(current, in: rt), .copyCommand("cd '\(current.guestMount)'"))
        XCTAssertTrue(pty.frames(1, timeout: 0.2).isEmpty)
        XCTAssertEqual(model.visibleTab, .overview)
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
        XCTAssertEqual(model.openTerminalProject(entries[0].folder, in: rt), .opened)
        XCTAssertEqual(rt.terminal.cwd, entries[0].path)

        try FileManager.default.removeItem(atPath: entries[1].folder.hostPath)
        XCTAssertEqual(model.openTerminalProject(entries[1].folder, in: rt), .refused)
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
        XCTAssertEqual(model.openTerminalProject(moved, in: rt), .refused)
        XCTAssertEqual(model.toast?.message, "「moved」未就绪，终端仍在原目录")
        XCTAssertEqual(rt.terminal.availableCwd(moved.guestMount, in: rt), rt.config.shareRoot)
        XCTAssertEqual(rt.terminal.availableCwd(entries[0].path, in: rt), entries[0].path)

        rt.setMountedSharesForTests(nil) // stopped: the overview judges by the Mac path again
        XCTAssertNil(model.terminalProjects(in: rt)[1].unavailable)
    }

    /// #549: a live shell's input line is unknown, so a usable project is never typed in. The menu gets
    /// the quoted `cd` for an explicit copy; the label stays and the pasteboard is untouched until then.
    func testPickingAProjectInALiveTerminalOffersTheCommandWithoutTyping() throws {
        let rt = try prepare([("kept", "kept")])
        let kept = rt.config.sharedFolders[0]
        rt.setMountedSharesForTests(["kept"])
        let pty = try PTYPeer(rt.terminal, cwd: rt.config.shareRoot)
        _ = pty.frames(1) // open
        var copied: [String] = []
        model.copyTerminalText = { copied.append($0); return true }

        XCTAssertEqual(model.openTerminalProject(kept, in: rt), .copyCommand("cd '\(kept.guestMount)'"))
        XCTAssertTrue(pty.frames(1, timeout: 0.3).isEmpty, "nothing reaches the shell")
        XCTAssertEqual(rt.terminal.cwd, rt.config.shareRoot)
        XCTAssertEqual(copied, [])

        model.copyTerminalDirectoryCommand("cd '\(kept.guestMount)'")
        XCTAssertEqual(copied, ["cd '\(kept.guestMount)'"])
        XCTAssertEqual(model.toast?.message, "已复制 cd 命令，回到命令提示符后粘贴")
        XCTAssertTrue(pty.frames(1, timeout: 0.3).isEmpty, "copying types nothing either")
    }

    /// #235: moved away while the guest runs: the click re-checks, types nothing, keeps the label, says why.
    func testProjectMovedWhileRunningIsRefusedAtTheClickWithoutTyping() throws {
        let rt = try prepare([("kept", "kept"), ("moved", "moved")])
        let moved = rt.config.sharedFolders[1]
        rt.setMountedSharesForTests(["kept", "moved"])
        let pty = try PTYPeer(rt.terminal, cwd: rt.config.shareRoot)
        _ = pty.frames(1) // open
        XCTAssertNil(model.terminalProjects(in: rt)[1].unavailable, "usable when the menu opened")

        try FileManager.default.removeItem(atPath: moved.hostPath)
        XCTAssertEqual(model.openTerminalProject(moved, in: rt), .refused)
        XCTAssertEqual(model.toast?.message, "「moved」已不存在，终端仍在原目录")
        XCTAssertEqual(rt.terminal.cwd, rt.config.shareRoot)
        XCTAssertTrue(pty.frames(1, timeout: 0.3).isEmpty, "nothing reaches the shell")
    }

    /// A NUL or line break in the path would end the `cd` line and run the rest: refused, nothing typed.
    func testPathWithControlCharactersIsRefusedWithoutTyping() throws {
        let rt = try prepare([("odd", "odd\nrm -rf x")])
        let odd = rt.config.sharedFolders[0]
        rt.setMountedSharesForTests([odd.shareName])
        let pty = try PTYPeer(rt.terminal, cwd: rt.config.shareRoot)
        _ = pty.frames(1) // open

        XCTAssertEqual(model.openTerminalProject(odd, in: rt), .invalidPath)
        guard case .error(let message)? = model.dialog else { return XCTFail("Expected a persistent directory error") }
        XCTAssertEqual(message, "无法进入「odd」，终端仍在原目录")
        XCTAssertNil(model.toast)
        for path in ["/home/claude/share/a\rb", "/home/claude/share/a\u{0}b"] {
            XCTAssertEqual(rt.terminal.requestChangeDirectory(path), .invalidPath)
        }
        XCTAssertEqual(rt.terminal.cwd, rt.config.shareRoot)
        XCTAssertTrue(pty.frames(1, timeout: 0.3).isEmpty, "nothing reaches the shell")
    }

    /// #235: a reconnect whose directory is no longer mounted asks the guest for ~/share in the OPEN frame.
    func testReconnectOpensTheShareRootWhenTheProjectIsNotMounted() throws {
        let rt = try prepare([("kept", "kept"), ("moved", "moved")])
        let moved = rt.config.sharedFolders[1]
        rt.setMountedSharesForTests(["kept"])
        let pty = try PTYPeer(rt.terminal, cwd: moved.guestMount)
        let open = try XCTUnwrap(pty.frames(1).first)
        XCTAssertEqual(open.kind, .open)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: open.payload) as? [String: Any])
        XCTAssertEqual(fields["cwd"] as? String, rt.config.shareRoot)
        XCTAssertEqual(rt.terminal.cwd, rt.config.shareRoot)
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

        func frames(_ count: Int, timeout: TimeInterval = 3) -> [PTYFrame] {
            var got: [PTYFrame] = []
            var buf = [UInt8](repeating: 0, count: 64 * 1024)
            let end = Date().addingTimeInterval(timeout)
            while got.count < count && Date() < end {
                let n = read(peer, &buf, buf.count)
                if n > 0 { got += (try? decoder.feed(Data(buf[0..<n]))) ?? []; continue }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return got
        }

        deinit { Darwin.close(peer) }
    }
}

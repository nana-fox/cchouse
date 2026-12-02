import CCHCore
import Darwin
import Foundation
import Virtualization

/// `run/control.sock` (0600, same-uid peers only) for the `cch` CLI (storage-layout.md §4).
@MainActor
final class ControlServer {
    private let path: String
    private var listenFD: Int32 = -1
    private weak var model: AppModel?
    private var live: [ObjectIdentifier: FDBridge] = [:]

    init(path: URL, model: AppModel) {
        self.path = path.path
        self.model = model
    }

    func start() throws {
        // Never steal a live socket from another running instance; only clear a stale one.
        if Self.isLive(path) { throw RuntimeError("另一个 cchouse 正在运行（\(path)）") }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RuntimeError("control.sock: socket") }
        guard var addr = Self.address(path) else { close(fd); throw RuntimeError("control.sock 路径过长") }
        let old = umask(0o177) // socket file created as 0600
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(old)
        guard rc == 0, listen(fd, 16) == 0 else { close(fd); throw RuntimeError("control.sock: bind/listen 失败（\(String(cString: strerror(errno)))）") }
        chmod(path, 0o600)
        listenFD = fd
        Thread.detachNewThread { [weak self] in self?.acceptLoop(fd) }
    }

    nonisolated static func address(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    nonisolated static func isLive(_ path: String) -> Bool {
        guard var addr = address(path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
        }
    }

    func stop() {
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        unlink(path)
    }

    nonisolated private func acceptLoop(_ fd: Int32) {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 {
                if errno == EINTR { continue }
                return
            }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(c, &uid, &gid) == 0, uid == getuid() else { close(c); continue }
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            Thread.detachNewThread { [weak self] in self?.serve(c) }
        }
    }

    /// Reads exactly one request line (≤ 64 KiB) without consuming bytes past `\n`.
    nonisolated private func readLine(_ fd: Int32) -> Data? {
        var line = Data()
        var byte: UInt8 = 0
        while line.count < 64 * 1024 {
            let n = read(fd, &byte, 1)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            if byte == 0x0A { return line }
            line.append(byte)
        }
        return nil
    }

    nonisolated private func reply(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { return }
                off += n
            }
        }
    }

    nonisolated private func serve(_ fd: Int32) {
        guard let line = readLine(fd) else { close(fd); return }
        let req: ControlRequest
        switch ControlRequest.parse(line) {
        case .failure(let e): reply(fd, ControlResponse.error(e.description, code: "bad_request")); close(fd); return
        case .success(let r): req = r
        }
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.dispatch(req, fd) } }
    }

    nonisolated private func finish(_ fd: Int32, _ data: Data) {
        DispatchQueue.global().async { [self] in self.reply(fd, data); close(fd) }
    }

    // Runs on main.
    private func dispatch(_ req: ControlRequest, _ fd: Int32) {
        guard let model else { finish(fd, ControlResponse.error("app shutting down")); return }
        if case .list = req {
            finish(fd, ControlResponse.list(model.runtimes.map { AccountSummary(id: $0.id.rawValue, displayName: $0.config.displayName, state: $0.phase) }))
            return
        }
        if case .getDefault = req {
            finish(fd, ControlResponse.defaultAccount(model.defaultID.flatMap(model.runtime).map(Self.summary),
                                                      accountCount: model.runtimes.count))
            return
        }
        guard let id = req.account, let rt = model.runtime(id) else {
            finish(fd, ControlResponse.error("账号不存在：\(req.account?.rawValue ?? "")", code: "not_found")); return
        }
        switch req {
        case .start:
            rt.start { r in
                switch r {
                case .success: self.finish(fd, ControlResponse.ok(["state": rt.phase.rawValue]))
                case .failure(let e): self.finish(fd, ControlResponse.error("\(e)", code: "start_failed"))
                }
            }
        case .stop:
            let accepted = rt.stop { self.finish(fd, ControlResponse.ok(["state": "stopped"])) }
            if !accepted { finish(fd, ControlResponse.error(rt.lifecycleRefusal ?? "正在升级环境", code: "busy")) }
        case .attach(_, let cols, let rows, let cwd, let exec, let share):
            let guestCwd: String?, notice: String?
            switch resolveCwd(cwd, share: share, rt: rt, model: model) {
            case .success(let r): (guestCwd, notice) = r
            case .failure(let e): finish(fd, e.data); return
            }
            withRunningVM(rt) { vm in
                guard let vm else { self.finish(fd, ControlResponse.error(rt.lastError ?? "启动失败", code: "start_failed")); return }
                Vsock.connectRetrying(vm, port: VsockPort.pty, attempts: 60) { r in
                    switch r {
                    case .failure(let e): self.finish(fd, ControlResponse.error("终端服务不可用：\(e.localizedDescription)", code: "guest_unavailable"))
                    case .success(let conn):
                        let open = PTYFrame.open(cols: cols, rows: rows, cwd: guestCwd, cmd: exec).encoded()
                        open.withUnsafeBytes { _ = write(conn.fileDescriptor, $0.baseAddress!, $0.count) }
                        self.bridge(client: fd, conn: conn, rt: rt,
                                    response: ControlResponse.ok(["cwd": guestCwd ?? NSNull(), "notice": notice ?? NSNull()]))
                    }
                }
            }
        case .sshProxy:
            withRunningVM(rt, needGUI: false) { vm in
                guard let vm else { self.finish(fd, ControlResponse.error(rt.lastError ?? "启动失败", code: "start_failed")); return }
                Vsock.connectRetrying(vm, port: VsockPort.ssh, attempts: 60) { r in
                    switch r {
                    case .failure(let e): self.finish(fd, ControlResponse.error("SSH 转发不可用：\(e.localizedDescription)", code: "guest_unavailable"))
                    case .success(let conn): self.bridge(client: fd, conn: conn, rt: rt, response: ControlResponse.ok())
                    }
                }
            }
        case .guestClipboardSet(_, let text):
            guard rt.vmState == .running else { finish(fd, ControlResponse.error("未开机", code: "not_running")); return }
            rt.guest.send(.clipboardSet(text)) { r in
                switch r {
                case .success: self.finish(fd, ControlResponse.ok(["bytes": text.utf8.count]))
                case .failure(let e): self.finish(fd, ControlResponse.error("\(e)", code: "guest_unavailable"))
                }
            }
        case .guestClipboardWait(_, let ms):
            guard rt.vmState == .running else { finish(fd, ControlResponse.error("未开机", code: "not_running")); return }
            rt.nextGuestClipboard(timeout: Double(ms) / 1000) { text in
                // Never echo the clipboard itself over the socket: digest + size only.
                guard let text else { self.finish(fd, ControlResponse.error("账号环境剪贴板无变化", code: "timeout")); return }
                self.finish(fd, ControlResponse.ok(["sha256": GuestClipboardDigest.sha256Hex(text), "bytes": text.utf8.count]))
            }
        case .setDefault:
            do {
                try model.setDefaultAccount(rt)
                finish(fd, ControlResponse.defaultAccount(Self.summary(rt), accountCount: model.runtimes.count))
            } catch {
                finish(fd, ControlResponse.error("设为默认账号失败：\(error)", code: "state_write_failed"))
            }
        case .list, .getDefault:
            break
        }
    }

    private static func summary(_ rt: AccountRuntime) -> AccountSummary {
        AccountSummary(id: rt.id.rawValue, displayName: rt.config.displayName, state: rt.phase)
    }

    private struct Refusal: Error { let data: Data }

    /// Maps the CLI's host cwd onto a shared folder. An unshared directory is never shared silently and
    /// never through an app window: `cch` asks 「共享当前目录？[Y/n]」 in the user's terminal (AttachCwd).
    private func resolveCwd(_ cwd: String?, share: AttachShare, rt: AccountRuntime,
                            model: AppModel) -> Result<(String?, String?), Refusal> {
        let usable = rt.config.sharedFolders.filter { rt.folderIssues[$0.id] == nil }
        switch AttachCwd.resolve(cwd, share: share, folders: usable, shareRoot: rt.config.shareRoot,
                                 dataRoot: model.store.paths.root.path) {
        case .guest(let g): return .success((g, nil))
        case .home(let notice): return .success((nil, notice))
        case .ask(let snap):
            let shown = FolderPolicy.display(snap.realPath)
            return .failure(Refusal(data: ControlResponse.error(
                "当前目录「\(shown)」尚未共享给 \(rt.config.displayName)。请在终端中确认共享（需要新版 cch），或在 cchouse 的「项目文件夹」里添加。",
                code: "folder_unshared", extra: ["folder_path": shown, "share_token": AttachShare.token(snap.identity)])))
        case .refuse(let m):
            return .failure(Refusal(data: ControlResponse.error(m, code: "folder_changed")))
        case .share(let snap):
            do {
                // Same checks as the app's 添加 path (revalidate + pin inside AccountRuntime.addFolder).
                let f = try rt.addFolder(snap)
                model.showToast("已共享 \(FolderPolicy.display(snap.realPath)) → \(FolderPolicy.guestDisplay(f.guestMount))（来自终端）")
                return .success((FolderPolicy.guestPath(forHost: snap.realPath, folders: rt.config.sharedFolders) ?? f.guestMount, nil))
            } catch {
                return .failure(Refusal(data: ControlResponse.error("共享失败：\(error)", code: "share_failed")))
            }
        }
    }

    private func withRunningVM(_ rt: AccountRuntime, needGUI: Bool = true, _ body: @escaping (VZVirtualMachine?) -> Void) {
        if rt.vmState == .running, let vm = rt.vm { body(vm); return }
        rt.start { _ in body(rt.vmState == .running ? rt.vm : nil) }
    }

    private func bridge(client fd: Int32, conn: VZVirtioSocketConnection, rt: AccountRuntime, response: Data) {
        reply(fd, response)
        rt.externalSessionOpened()
        var key: ObjectIdentifier!
        let b = FDBridge(fd, conn.fileDescriptor, keepAlive: [conn]) { [weak self] in
            DispatchQueue.main.async {
                conn.close()
                close(fd)
                rt.externalSessionClosed()
                self?.live.removeValue(forKey: key)
            }
        }
        key = ObjectIdentifier(b)
        live[key] = b
        b.start()
    }
}

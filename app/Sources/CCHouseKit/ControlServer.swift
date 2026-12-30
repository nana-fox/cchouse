import AppKit
import CCHCore
import CryptoKit
import Darwin
import Foundation
import os
import Virtualization

/// `run/control.sock` (0600, same-uid peers only) for the `cch` CLI (storage-layout.md §4).
@MainActor
final class ControlServer {
    private let path: String
    private var listenFD: Int32 = -1
    private weak var model: AppModel?
    private final class LiveSession {
        let account: AccountID
        let bridge: FDBridge
        let isPTY: Bool
        let bootID: String?
        var pasteToken: String?

        init(account: AccountID, bridge: FDBridge, isPTY: Bool, bootID: String?, pasteToken: String?) {
            self.account = account
            self.bridge = bridge
            self.isPTY = isPTY
            self.bootID = bootID
            self.pasteToken = pasteToken
        }
    }

    private struct ImagePasteWork {
        let id: UUID
        let session: LiveSession
        let task: Task<Void, Never>
        let watch: DispatchSourceRead
    }

    var hasPasteboardImage: () -> Bool = { ClipboardImageReader.hasImageOnPasteboard() }
    var readPasteboardPNG: () -> Data? = { ClipboardImageReader.readPNG() }
    var pasteboardChangeCount: () -> Int = { NSPasteboard.general.changeCount }
    var sendImageRequest: (AccountRuntime, GuestProtocol.Request) async throws -> GuestChannel.Body = {
        try await $0.guest.sendAsync($1, timeout: 5)
    }
    private var imagePasteWork: [Int32: ImagePasteWork] = [:]
    private var lastImagePaste: (id: UUID, task: Task<Void, Never>)?

    @MainActor
    final class GuestSocket {
        let fileDescriptor: Int32
        private let release: () -> Void

        init(_ fileDescriptor: Int32, release: @escaping () -> Void) {
            self.fileDescriptor = fileDescriptor
            self.release = release
        }

        func close() { release() }
    }

    nonisolated static let defaultHandshakeTimeout: TimeInterval = 70
    nonisolated static let upgradeHandshakeMaxWait: TimeInterval = 660
    nonisolated static let defaultReadTimeout: TimeInterval = 5
    nonisolated static let defaultMaxConcurrentReaders = 32
    private nonisolated let maxConcurrentReaders: Int
    private nonisolated let activeReaders = OSAllocatedUnfairLock<Int>(initialState: 0)
    #if DEBUG
    var handshakeTimeoutForTesting: TimeInterval?
    var upgradePollIntervalForTesting: TimeInterval?
    var upgradeHandshakeMaxWaitForTesting: TimeInterval?
    private nonisolated let readTimeoutOverrideLock = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)
    var readTimeoutForTesting: TimeInterval? {
        get { readTimeoutOverrideLock.withLock { $0 } }
        set { readTimeoutOverrideLock.withLock { $0 = newValue } }
    }
    #endif

    @MainActor
    final class PendingHandshake {
        let fd: Int32
        let runtime: AccountRuntime
        var connection: GuestSocket?
        var task: Task<Void, Never>?
        var clientWatch: DispatchSourceRead?
        /// True while waiting on `rt.start` inside `withRunningVM`; allows start's own error
        /// callback to report `start_failed` instead of being preempted by `teardown`'s revocation.
        var awaitingStart = false

        init(fd: Int32, runtime: AccountRuntime) {
            self.fd = fd
            self.runtime = runtime
        }

        func cancel() {
            clientWatch?.cancel()
            task?.cancel()
            if let connection {
                shutdown(connection.fileDescriptor, SHUT_RDWR)
                connection.close()
                self.connection = nil
            }
        }
    }

    private var live: [UUID: LiveSession] = [:]
    private var requests: Set<Int32> = []
    private var pluginWork: [Int32: Task<Void, Never>] = [:]
    private var drained: (() -> Void)?
    private var pendingHandshakes: [Int32: PendingHandshake] = [:]
    private var closingReplies = 0

    nonisolated private static let shutdownResponse = ControlResponse.error("cchouse 正在退出", code: "busy")

    init(path: URL, model: AppModel, maxConcurrentReaders: Int = ControlServer.defaultMaxConcurrentReaders) {
        self.path = path.path
        self.model = model
        self.maxConcurrentReaders = max(1, maxConcurrentReaders)
    }

    func start() throws {
        // Never steal a live socket from another running instance; only clear a stale one.
        if Self.isLive(path) { throw RuntimeError("另一个 cchouse 正在运行（\(path)）") }
        let parentURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var parentStat = stat()
        if lstat(parentURL.path, &parentStat) == 0,
           (parentStat.st_mode & S_IFMT) == S_IFDIR,
           parentStat.st_uid == getuid(),
           (parentStat.st_mode & S_ISVTX) == 0 {
            _ = chmod(parentURL.path, 0o700)
        }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RuntimeError("control.sock: socket") }
        guard var addr = Self.address(path) else { close(fd); throw RuntimeError("control.sock 路径过长") }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else { close(fd); throw RuntimeError("control.sock: bind 失败（\(String(cString: strerror(errno)))）") }
        guard chmod(path, 0o600) == 0 else {
            let err = errno
            close(fd)
            unlink(path)
            throw RuntimeError("control.sock: chmod 失败（\(String(cString: strerror(err)))）")
        }
        guard listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            unlink(path)
            throw RuntimeError("control.sock: listen 失败（\(String(cString: strerror(err)))）")
        }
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
        stopListening()
        unlink(path)
        for fd in Array(requests) { finish(fd, Self.shutdownResponse) }
        live.values.forEach { $0.bridge.cancel() }
    }

    private func stopListening() {
        guard listenFD >= 0 else { return }
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
        listenFD = -1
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
            // Bound concurrent pre-read threads so stalled local clients cannot exhaust threads.
            let admitted = activeReaders.withLock { count -> Bool in
                guard count < maxConcurrentReaders else { return false }
                count += 1
                return true
            }
            guard admitted else { close(c); continue }
            let readers = activeReaders
            Thread.detachNewThread { [weak self] in
                defer { readers.withLock { $0 -= 1 } }
                guard let self else { close(c); return }
                self.serve(c)
            }
        }
    }

    /// Reads exactly one request line (≤ 64 KiB) without consuming bytes past `\n`.
    nonisolated private func readLine(_ fd: Int32, deadline: ContinuousClock.Instant) -> Data? {
        var line = Data()
        var byte: UInt8 = 0
        while line.count < 64 * 1024 {
            let remaining = ContinuousClock.now.duration(to: deadline)
            let remSeconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
            guard remSeconds > 0 else { return nil }
            let n = read(fd, &byte, 1)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            if byte == 0x0A { return line }
            line.append(byte)
        }
        return nil
    }

    nonisolated private func reply(_ fd: Int32, _ data: Data) {
        // A local client that never reads must not hold shutdown indefinitely. Reset the timeout
        // after the handshake so it does not apply to streaming PTY and SSH traffic.
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
        defer {
            timeout.tv_sec = 0
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
        }
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { return }
                off += n
            }
        }
    }

    nonisolated private var effectiveReadTimeout: TimeInterval {
        #if DEBUG
        if let override = readTimeoutOverrideLock.withLock({ $0 }) { return max(0.01, override) }
        #endif
        return Self.defaultReadTimeout
    }

    nonisolated private static func setReceiveTimeout(_ fd: Int32, seconds: TimeInterval) {
        var timeout: timeval
        if seconds <= 0 {
            timeout = timeval(tv_sec: 0, tv_usec: 0)
        } else {
            let whole = Int(seconds)
            let fracUsec = __darwin_suseconds_t((seconds - Double(whole)) * 1_000_000)
            timeout = timeval(tv_sec: whole, tv_usec: whole == 0 ? max(10_000, fracUsec) : fracUsec)
        }
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    nonisolated private func serve(_ fd: Int32) {
        let timeout = effectiveReadTimeout
        Self.setReceiveTimeout(fd, seconds: timeout)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int64(max(10, timeout * 1000))))
        guard let line = readLine(fd, deadline: deadline) else { close(fd); return }
        // Clear SO_RCVTIMEO after handshake line so streaming PTY / SSH sessions never time out.
        Self.setReceiveTimeout(fd, seconds: 0)
        let req: ControlRequest
        switch ControlRequest.parse(line) {
        case .failure(let e): reply(fd, ControlResponse.error(e.description, code: "bad_request")); close(fd); return
        case .success(let r): req = r
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { close(fd); return }
            self.dispatch(req, fd)
        }
    }

    private func finish(_ fd: Int32, _ data: Data) {
        guard requests.remove(fd) != nil else { return }
        pluginWork.removeValue(forKey: fd)?.cancel()
        if let work = imagePasteWork.removeValue(forKey: fd) {
            work.watch.cancel()
            work.task.cancel()
        }
        if let pending = pendingHandshakes.removeValue(forKey: fd) {
            pending.cancel()
            pending.runtime.externalSessionClosed()
        }
        closingReplies += 1
        DispatchQueue.global().async { [self] in
            reply(fd, data)
            close(fd)
            DispatchQueue.main.async {
                self.closingReplies -= 1
                self.finishDrain()
            }
        }
    }

    /// Reject new dispatch first, complete accepted requests with a shutdown response, then drain
    /// existing bridged sessions before the model asks Virtualization.framework to stop the VMs.
    func drainForShutdown(_ completion: @escaping () -> Void) {
        stopListening()
        for fd in Array(requests) { finish(fd, Self.shutdownResponse) }
        drained = completion
        live.values.forEach { $0.bridge.cancel() }
        finishDrain()
    }

    private func finishDrain() {
        guard live.isEmpty, pendingHandshakes.isEmpty, closingReplies == 0, let drained else { return }
        self.drained = nil
        drained()
    }

    // Runs on main.
    private func dispatch(_ req: ControlRequest, _ fd: Int32) {
        guard let model, !model.isQuitting else {
            DispatchQueue.global().async { [self] in reply(fd, Self.shutdownResponse); close(fd) }
            return
        }
        requests.insert(fd)
        switch req {
        case .pluginList, .pluginOn, .pluginOff, .pluginUse, .pluginUnuse, .pluginAdd, .pluginRemove:
            pluginWork[fd] = Task { [weak self, weak model] in
                guard let self, let model else { return }
                let result = await self.pluginResponse(req, model: model, fd: fd)
                self.pluginWork[fd] = nil
                self.finish(fd, result)
            }
            return
        default: break
        }
        if case .list = req {
            finish(fd, ControlResponse.list(model.runtimes.map(Self.summary)))
            return
        }
        if case .getDefault = req {
            finish(fd, ControlResponse.defaultAccount(model.defaultID.flatMap(model.runtime).map(Self.summary),
                                                      accountCount: model.runtimes.count))
            return
        }
        if case .pasteClipboardImage(let account, let token) = req {
            guard let rt = model.runtime(account),
                  let session = live.values.first(where: { $0.account == account && $0.pasteToken == token }),
                  session.bridge.isLive else {
                finish(fd, ControlResponse.error("图片粘贴会话无效", code: "bad_request"))
                return
            }
            pasteClipboardImage(for: rt, session: session, fd: fd)
            return
        }
        guard let id = req.account, let rt = model.runtime(id) else {
            finish(fd, ControlResponse.error("环境不存在：\(req.account?.rawValue ?? "")", code: "not_found")); return
        }
        if let refusal = rt.lifecycleRefusal {
            // These requests all wait for start() before opening a guest channel.
            // The existing session checks still run after the ordinary boot.
            let waitsForStart = switch req {
            case .start, .attach, .sshProxy: true
            case .attachV2(_, let session): !session.isVersionProbe
            default: false
            }
            let routesStop: Bool = if case .stop = req {
                rt.canCancelBrowser || (rt.stopWedged && !rt.isAdmissionClosed)
            } else { false }
            guard (waitsForStart && rt.canJoinUpgrade) || routesStop else {
                finish(fd, ControlResponse.error(refusal, code: "busy"))
                return
            }
        }
        switch req {
        case .start:
            // An in-flight start keeps its existing readiness waiter.
            if rt.vmState == .stopped, let refusal = rt.powerControl.startRefusal {
                finish(fd, ControlResponse.error(refusal, code: "start_failed"))
                return
            }
            rt.start { r in
                switch r {
                case .success: self.finish(fd, ControlResponse.ok(["state": rt.phase.rawValue]))
                case .failure(let e): self.finish(fd, ControlResponse.error(UserErrorFormatter.message(e), code: "start_failed"))
                }
            }
        case .stop:
            let accepted = rt.stop {
                if rt.stopWedged {
                    self.finish(fd, ControlResponse.error(rt.lifecycleRefusal ?? rt.lastError ?? "环境未能停止，请重启 cchouse",
                                                          code: "stop_failed"))
                } else {
                    self.finish(fd, ControlResponse.ok(["state": "stopped"]))
                }
            }
            if !accepted {
                if rt.stopWedged {
                    finish(fd, ControlResponse.error(rt.lifecycleRefusal ?? rt.lastError ?? "环境未能停止，请重启 cchouse",
                                                     code: "stop_failed"))
                } else {
                    finish(fd, ControlResponse.error(rt.powerControl.shutdownRefusal ?? "请等待环境操作完成", code: "busy"))
                }
            }
        case .attach(_, let cols, let rows, let cwd, let exec, let share):
            if rt.vmState == .stopped, let refusal = rt.powerControl.startRefusal {
                finish(fd, ControlResponse.error(refusal, code: "start_failed"))
                return
            }
            let guestCwd: String?, notice: String?
            switch resolveCwd(cwd, share: share, rt: rt, model: model) {
            case .success(let r): (guestCwd, notice) = r
            case .failure(let e): finish(fd, e.data); return
            }
            let pending = reserveSession(fd, rt)
            connectGuest(pending, port: VsockPort.pty) { vm, conn in
                let dupFD = fcntl(conn.fileDescriptor, F_DUPFD_CLOEXEC, 0)
                guard dupFD >= 0 else { self.finish(fd, Self.sessionRefusal); return }
                let open = PTYFrame.open(cols: cols, rows: rows, cwd: guestCwd, cmd: exec).encoded()
                Self.sendPTYOpen(open, to: dupFD) { error in
                    close(dupFD)
                    guard self.checkSession(pending, instance: ObjectIdentifier(vm)) else { return }
                    if let error {
                        self.finish(fd, ControlResponse.error("无法打开终端：\(String(cString: strerror(error)))",
                                                              code: "guest_unavailable"))
                        return
                    }
                    self.bridge(pending, response: ControlResponse.ok(["cwd": guestCwd ?? NSNull(), "notice": notice ?? NSNull()]),
                                isPTY: true)
                }
            }
        case .attachV2(_, let session):
            attachV2(session, account: rt, model: model, fd: fd)
        case .sshProxy:
            if rt.vmState == .stopped, let refusal = rt.powerControl.startRefusal {
                finish(fd, ControlResponse.error(refusal, code: "start_failed"))
                return
            }
            let pending = reserveSession(fd, rt)
            connectGuest(pending, port: VsockPort.ssh) { _, _ in
                self.bridge(pending, response: ControlResponse.ok())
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
                guard let text else { self.finish(fd, ControlResponse.error("环境剪贴板无变化", code: "timeout")); return }
                self.finish(fd, ControlResponse.ok(["sha256": GuestClipboardDigest.sha256Hex(text), "bytes": text.utf8.count]))
            }
        case .setDefault:
            do {
                try model.setDefaultAccount(rt)
                finish(fd, ControlResponse.defaultAccount(Self.summary(rt), accountCount: model.runtimes.count))
            } catch {
                finish(fd, ControlResponse.error("设为默认环境失败：\(error)", code: "state_write_failed"))
            }
        case .list, .getDefault, .pasteClipboardImage, .pluginList, .pluginOn, .pluginOff, .pluginUse, .pluginUnuse, .pluginAdd, .pluginRemove:
            break
        }
    }

    private func pluginResponse(_ request: ControlRequest, model: AppModel, fd: Int32) async -> Data {
        do {
            switch request {
            case .pluginList:
                let rows = try model.plugins.list()
                let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rows))
                return ControlResponse.ok(["plugins": encoded])
            case .pluginOn(let id, let selection):
                let result = try await model.plugins.enable(id, selection: selection)
                return ControlResponse.ok(["account": result.account.rawValue, "plugin": result.plugin,
                                           "state": result.state.rawValue, "host": "127.0.0.1",
                                           "port": result.port, "listening": result.listening])
            case .pluginOff(let id, let selection):
                let result = try await model.plugins.disable(id, selection: selection)
                return ControlResponse.ok(["account": result.account.rawValue, "plugin": id, "state": PluginPhase.stopped.rawValue])
            case .pluginUse(let id, let selection, let expected):
                let result = try await model.plugins.use(id, selection: selection, replacingLoopback: expected) {
                    var byte: UInt8 = 0
                    return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
                }
                var fields: [String: Any] = ["account": result.account.rawValue, "plugin": id,
                                             "waiting_for_vm": result.waitingForVM]
                fields["replaced_loopback"] = result.replacedLoopback
                fields["stashed_keys"] = result.stashedKeys
                fields["model_action"] = result.modelAction?.rawValue
                return ControlResponse.ok(fields)
            case .pluginUnuse:
                let result = try model.plugins.unuse()
                return ControlResponse.ok(["kept_keys": result?.keptKeys ?? []])
            case .pluginAdd(let path):
                let entry = try await model.plugins.addLocal(path)
                return ControlResponse.ok(["plugin": entry.id, "version": entry.version, "sha256": entry.sha256])
            case .pluginRemove(let id):
                let pending = try await model.plugins.remove(id)
                return ControlResponse.pluginRemoved(id, pendingAccounts: pending)
            default:
                return ControlResponse.error("无效的扩展请求", code: "bad_request")
            }
        } catch {
            let code = PluginManager.errorCode(error)
            let extra: [String: Any]
            if code == .accountAmbiguous {
                extra = ["extra": ["accounts": (try? model.store.pluginAccountIDs().map(\.rawValue)) ?? []]]
            } else {
                extra = [:]
            }
            return ControlResponse.error(PluginManager.errorMessage(error), code: code.rawValue, extra: extra)
        }
    }

    private static func imageDisposition(_ disposition: String, notice: String? = nil) -> Data {
        var fields = ["disposition": disposition]
        fields["notice"] = notice
        return ControlResponse.ok(fields)
    }

    static func imagePastedNotice(for rt: AccountRuntime) -> String {
        "已将剪贴板图片粘贴到「\(rt.config.displayName)」"
    }

    private func imagePasteRefusal(for rt: AccountRuntime, session: LiveSession) -> String? {
        guard session.pasteToken != nil, session.bridge.isLive, rt.vmState == .running,
              rt.lifecycleRefusal == nil, rt.guest.interactionsAllowed,
              let peer = rt.shareFence.peer, peer.supportsClipboardImage, peer.bootID == session.bootID else {
            return "当前环境状态暂不支持粘贴图片"
        }
        return nil
    }

    private func pasteClipboardImage(for rt: AccountRuntime, session: LiveSession, fd: Int32) {
        guard hasPasteboardImage() else { finish(fd, Self.imageDisposition("passthrough")); return }
        if let refusal = imagePasteRefusal(for: rt, session: session) {
            finish(fd, Self.imageDisposition("cancelled", notice: refusal))
            return
        }

        let watchFD = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard watchFD >= 0 else { finish(fd, Self.imageDisposition("cancelled")); return }
        let changeCount = pasteboardChangeCount()
        let id = UUID()
        let previous = lastImagePaste?.task
        let task = Task {
            defer { if lastImagePaste?.id == id { lastImagePaste = nil } }
            // Serialize confirmation and publication: guestd has one pending image slot per VM.
            await previous?.value
            guard !Task.isCancelled else { return }
            let response = await transferClipboardImage(to: rt, session: session, changeCount: changeCount)
            guard let work = imagePasteWork[fd], work.id == id else { return }
            imagePasteWork.removeValue(forKey: fd)
            work.watch.cancel()
            finish(fd, response)
        }
        let watch = DispatchSource.makeReadSource(fileDescriptor: watchFD, queue: .main)
        watch.setCancelHandler { close(watchFD) }
        watch.setEventHandler { [weak self] in
            guard let self, self.imagePasteWork[fd]?.id == id else { return }
            self.finish(fd, Self.imageDisposition("cancelled"))
        }
        imagePasteWork[fd] = ImagePasteWork(id: id, session: session, task: task, watch: watch)
        lastImagePaste = (id, task)
        watch.resume()
    }

    private func transferClipboardImage(to rt: AccountRuntime, session: LiveSession, changeCount: Int) async -> Data {
        let vm = rt.readyVM
        let boot = session.bootID
        let interrupted = "图片粘贴已取消，环境或会话已变化"
        func refusal() -> String? {
            guard !Task.isCancelled, rt.readyVM == vm else { return interrupted }
            return imagePasteRefusal(for: rt, session: session)
        }
        func changedClipboard() -> Data? {
            guard pasteboardChangeCount() != changeCount else { return nil }
            return hasPasteboardImage() ? Self.imageDisposition("cancelled", notice: "剪贴板已变化，请重新按 Ctrl-V")
                                        : Self.imageDisposition("passthrough")
        }

        if let reason = refusal() { return Self.imageDisposition("cancelled", notice: reason) }
        if let changed = changedClipboard() { return changed }
        guard let png = readPasteboardPNG() else { return Self.imageDisposition("passthrough") }
        guard !png.isEmpty, png.count <= GuestProtocol.clipboardImageMax else {
            return Self.imageDisposition("cancelled", notice: "剪贴板图片转换为 PNG 后超过 3 MiB 上限或无法转换")
        }
        guard png.starts(with: GuestProtocol.pngSignature) else {
            return Self.imageDisposition("cancelled", notice: "剪贴板图片无法转换为 PNG")
        }

        let transferID = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        func send(_ request: GuestProtocol.Request) async throws {
            if let reason = refusal() { throw RuntimeError(reason) }
            let reply = try await sendImageRequest(rt, request)
            guard reply["ok"]?.bool == true else { throw RuntimeError("环境未确认图片传输") }
        }

        do {
            try await send(.clipboardImageBegin(transferID: transferID, totalBytes: png.count, sha256: digest))
            let chunkSize = 768 * 1024
            for offset in stride(from: png.startIndex, to: png.endIndex, by: chunkSize) {
                let chunk = png[offset..<min(offset + chunkSize, png.endIndex)]
                try await send(.clipboardImageChunk(transferID: transferID, dataBase64: chunk.base64EncodedString()))
            }
            try await send(.clipboardImageCommit(transferID: transferID))
            if let reason = refusal() { throw RuntimeError(reason) }
            return Self.imageDisposition("ready", notice: Self.imagePastedNotice(for: rt))
        } catch {
            if rt.readyVM == vm, rt.shareFence.peer?.bootID == boot {
                _ = try? await sendImageRequest(rt, .clipboardImageClear)
            }
            return Self.imageDisposition("cancelled", notice: "图片传输失败：环境未确认图片已就绪")
        }
    }

    private static func summary(_ rt: AccountRuntime) -> AccountSummary {
        let lifecycle = switch rt.vmState {
        case .starting: "starting"
        case .running: "running"
        case .stopping: "stopping"
        case .stopped: "stopped"
        }
        return AccountSummary(id: rt.id.rawValue, displayName: rt.config.displayName, state: rt.phase, lifecycle: lifecycle)
    }

    struct Refusal: Error { let data: Data }

    private static let cwdUnavailable = ControlResponse.error("工作目录不可用或未获授权", code: "cwd_unavailable")

    private static func changedApproval(_ share: AttachShare) -> Data {
        if case .allow(_, true) = share {
            return ControlResponse.error(AttachCwd.approvalChanged, code: "folder_changed")
        }
        return ControlResponse.error("确认后目录已变化，请重新授权", code: "folder_changed")
    }

    func hasLivePTY(for account: AccountID) -> Bool {
        live.values.contains { $0.account == account && $0.isPTY && $0.bridge.isLive }
    }

    private func sharePrompt(_ snap: FolderSnapshot, rt: AccountRuntime, message: String) -> Data {
        var fields: [String: Any] = ["folder_path": FolderPolicy.display(snap.realPath),
                                     "share_token": AttachShare.token(snap.identity)]
        do {
            let existing = try rt.terminalFolder(for: snap)
            if existing?.readOnly == true { fields["share_read_only"] = true }
            if existing == nil && rt.hasConnectedTerminal(in: self) { fields["share_interrupt_warning"] = true }
        } catch {
            return ControlResponse.error("\(error)", code: "cwd_unavailable")
        }
        return ControlResponse.error(message, code: "folder_unshared", extra: fields)
    }

    private func strictCwd(_ session: AttachV2, rt: AccountRuntime, model: AppModel) -> AttachCwd.StrictOutcome {
        AttachCwd.strict(session.cwd, share: session.share, tty: session.tty,
                         folders: rt.config.sharedFolders.filter { rt.folderIssues[$0.id] == nil },
                         dataRoot: model.store.paths.root.path)
    }

    private func attachV2(_ session: AttachV2, account rt: AccountRuntime, model: AppModel, fd: Int32) {
        if session.isVersionProbe {
            if let startupError = rt.guestStartupError {
                finish(fd, ControlResponse.error(startupError, code: "start_failed"))
                return
            }
            if !Self.isGuestReadyForDirectAttach(rt) {
                finish(fd, ControlResponse.error("环境未运行", code: "not_running"))
                return
            }
        } else if rt.vmState == .stopped, let refusal = rt.powerControl.startRefusal {
            finish(fd, ControlResponse.error(refusal, code: "start_failed"))
            return
        }
        let intent = strictCwd(session, rt: rt, model: model)
        switch intent {
        case .unavailable: finish(fd, Self.cwdUnavailable); return
        case .changed:
            finish(fd, Self.changedApproval(session.share)); return
        case .ask(let snapshot):
            finish(fd, sharePrompt(snapshot, rt: rt, message: "当前目录尚未共享给该环境"))
            return
        case .share(let snap):
            // Refuse stale consent before boot. The actual write repeats this check after boot.
            do { _ = try rt.approvedTerminalFolder(for: snap, approval: session.share) }
            catch { finish(fd, ControlResponse.error("\(error)", code: "folder_changed")); return }
        case .home, .guestPath, .mounted: break
        }
        let pending = reserveSession(fd, rt, strict: true)
        let open: (Result<VZVirtualMachine, Error>) -> Void = { result in
            guard self.checkSession(pending) else { return }
            switch result {
            case .failure(let error):
                self.finish(fd, ControlResponse.error(UserErrorFormatter.message(error), code: "start_failed"))
            case .success(let vm):
                pending.task = Task {
                    await self.openStrictSession(pending, vm: vm, session: session, intent: intent, model: model)
                }
            }
        }
        if session.isVersionProbe {
            if let startupError = rt.guestStartupError {
                open(.failure(RuntimeError(startupError)))
            } else if Self.isGuestReadyForDirectAttach(rt), let vm = rt.vm {
                open(.success(vm))
            } else {
                finish(fd, ControlResponse.error("环境未运行", code: "not_running"))
            }
        } else {
            withRunningVM(rt, pending: pending, open)
        }
    }

    private func openStrictSession(_ pending: PendingHandshake, vm: VZVirtualMachine, session: AttachV2,
                                   intent: AttachCwd.StrictOutcome, model: AppModel) async {
        var caps = Set(AttachV2.baseCaps + session.requiredCaps)
        let rt = pending.runtime, fd = pending.fd
        let cwd: PTYFrame.Open2.Cwd
        let shown: String?, notice: String?
        var admitted: ShareFenceCoordinator.Committed?
        var shareNotice: String?
        switch intent {
        case .home(let explanation):
            cwd = .guestHome; shown = nil; notice = explanation
        case .guestPath(let path):
            cwd = .guestPath(path); shown = path; notice = nil
        case .mounted, .share:
            caps.insert("share_fence")
            let fence = rt.shareFence
            let identified = await fence.wait { fence.peer != nil }
            guard checkSession(pending, instance: ObjectIdentifier(vm)) else { return }
            guard identified, let peer = fence.peer else { finish(fd, Self.sessionRefusal); return }
            if rt.config.samePath { caps.insert("same_path") }
            guard caps.isSubset(of: Set(peer.capabilities)),
                  !caps.contains(AttachV2.requireCgroupReap) || peer.cgroupReap else {
                finish(fd, Self.handshakeError(.unsupported)); return
            }
            if case .share(let approved) = intent {
                // Recheck the exact approval after boot and capability discovery. The original host
                // spelling may have changed while the CLI was waiting.
                let fresh = strictCwd(session, rt: rt, model: model)
                if fresh == .share(approved) {
                    do {
                        let count = rt.config.sharedFolders.count
                        _ = try rt.shareFromTerminal(approved, approval: session.share)
                        let added = rt.config.sharedFolders.count > count
                        if added && rt.hasConnectedTerminal(in: self) {
                            shareNotice = AttachCwd.reopenNotice
                        } else if !added || live.values.contains(where: { $0.account == rt.id && $0.bridge.isLive }) {
                            // Keep the same-path toast for pipes and SSH, excluding our own pending handshake.
                            model.notifySamePathFolderChange(rt)
                        }
                    } catch let issue as SamePathPolicy.Issue {
                        finish(fd, ControlResponse.error(issue.description, code: "cwd_unavailable")); return
                    } catch let issue as RuntimeError {
                        finish(fd, ControlResponse.error(issue.description, code: "folder_changed")); return
                    } catch {
                        finish(fd, ControlResponse.error("目录已变化或无法共享", code: "folder_changed")); return
                    }
                } else if case .changed = fresh {
                    finish(fd, Self.changedApproval(session.share)); return
                } else if case .mounted = fresh {
                    guard case .host(let path) = session.cwd, (try? FolderPolicy.inspect(path)) == approved else {
                        finish(fd, Self.cwdUnavailable); return
                    }
                } else {
                    finish(fd, Self.cwdUnavailable); return
                }
            }
            fence.retryIfTransientlyFailed()
            let settled = await fence.wait(timeout: 11) {
                fence.committed != nil || fence.peer?.supportsFence == false || fence.hasFailedCurrentRevision
            }
            guard checkSession(pending, instance: ObjectIdentifier(vm)) else { return }
            if fence.peer?.supportsFence == false { finish(fd, Self.handshakeError(.unsupported)); return }
            if fence.hasFailedCurrentRevision {
                let reason = (fence.hasPermanentlyFailedCurrentRevision ? rt.lastShareMountError : nil)
                    ?? fence.failureReason ?? "共享目录同步失败"
                finish(fd, ControlResponse.error(reason, code: "cwd_unavailable"))
                return
            }
            guard settled, let snapshot = fence.committed else { finish(fd, Self.sessionRefusal); return }
            guard case .mounted(let name, let parts, let display, let root) = strictCwd(session, rt: rt, model: model),
                  snapshot.names.contains(name), rt.isMountedShare(name, matching: root) else {
                finish(fd, Self.cwdUnavailable); return
            }
            let samePath = rt.config.samePath
            if samePath {
                caps.insert("same_path")
                guard fence.peer?.supportsSamePath == true else { finish(fd, Self.handshakeError(.unsupported)); return }
            } else if !session.requiredCaps.contains("same_path") {
                caps.remove("same_path")
            }
            let mapped: MappedDirectory
            switch Self.sharedWorkingDirectory(snapshot: snapshot, name: name, parts: parts, root: root,
                                               display: display, samePath: samePath) {
            case .success(let directory): mapped = directory
            case .failure(let refusal): finish(fd, refusal.data); return
            }
            admitted = snapshot
            cwd = mapped.cwd
            shown = mapped.shown
            if session.tty && !session.isVersionProbe {
                let mountedRoots = rt.config.sharedFolders.filter { snapshot.names.contains($0.shareName) }.map(\.hostPath)
                let git = GitWorktreeDiagnostic.notice(hostCwd: mapped.hostPath, sharedRoots: mountedRoots,
                                                       samePathActive: samePath)
                let notices = [shareNotice, git].compactMap { $0 }
                notice = notices.isEmpty ? nil : notices.joined(separator: "\n")
            } else {
                notice = nil
            }
        case .ask, .changed, .unavailable:
            finish(fd, Self.cwdUnavailable); return
        }

        guard checkSession(pending, instance: ObjectIdentifier(vm)) else { return }
        let open = PTYFrame.Open2(cols: session.cols, rows: session.rows, cmd: session.exec, tty: session.tty,
                                  stdin: session.stdin, cwd: cwd, requiredCaps: caps.sorted(), env: session.env)
        dialGuest(pending, vm: vm, port: VsockPort.pty, attempts: 10) { vm, _ in
            if let admitted, admitted != rt.shareFence.committed {
                self.finish(fd, Self.sessionRefusal); return
            }
            self.negotiate(pending, open: open, shown: shown, notice: notice, instance: ObjectIdentifier(vm))
        }
    }

    struct MappedDirectory {
        let cwd: PTYFrame.Open2.Cwd
        let shown: String
        let hostPath: String
    }

    static func sharedWorkingDirectory(snapshot: ShareFenceCoordinator.Committed, name: String, parts: [String],
                                       root: FolderSnapshot, display: String, samePath: Bool) -> Result<MappedDirectory, Refusal> {
        guard !samePath || snapshot.samePathShares.contains(name) else { return .failure(Refusal(data: cwdUnavailable)) }
        let hostPath = ([root.realPath] + parts).joined(separator: "/")
        let cwd = PTYFrame.Open2.Cwd.hostPath(shareName: name, relativeComponents: parts, guestdBootID: snapshot.bootID,
                                             generation: snapshot.generation, samePath: samePath)
        return .success(MappedDirectory(cwd: cwd, shown: samePath ? hostPath : display, hostPath: hostPath))
    }

    func negotiate(_ pending: PendingHandshake, open: PTYFrame.Open2, shown: String?, notice: String?,
                   instance: ObjectIdentifier?) {
        guard checkSession(pending, instance: instance), let connection = pending.connection else { return }
        let dupFD = fcntl(connection.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard dupFD >= 0 else { finish(pending.fd, Self.sessionRefusal); return }
        _ = fcntl(dupFD, F_SETNOSIGPIPE, 1)
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = PTYHandshake.run(fd: dupFD, open: open)
            close(dupFD)
            DispatchQueue.main.async {
                guard self.checkSession(pending, instance: instance) else { return }
                switch outcome {
                case .failure(let failure): self.finish(pending.fd, Self.handshakeError(failure))
                case .success(let accepted):
                    let pasteToken = open.tty ? UUID().uuidString : nil
                    var fields: [String: Any] = ["mode": open.tty ? "pty" : "pipe",
                                                 "caps": accepted.opened.caps, "cgroup_reap": accepted.opened.cgroupReap,
                                                 "cwd": shown ?? NSNull(), "notice": notice ?? NSNull()]
                    fields["paste_token"] = pasteToken
                    self.bridge(pending, response: ControlResponse.ok(fields), prefix: accepted.prefix, isPTY: open.tty,
                                pasteToken: pasteToken, bootID: accepted.opened.guestdBootID)
                }
            }
        }
    }

    private static func handshakeError(_ failure: PTYHandshake.Failure) -> Data {
        ControlResponse.error(failure.message, code: failure.code)
    }

    /// Maps the CLI's host cwd onto a shared folder. An unshared directory is never shared silently and
    /// never through an app window: `cch` asks 「共享当前目录？[Y/n]」 in the user's terminal (AttachCwd).
    func resolveCwd(_ cwd: String?, share: AttachShare, rt: AccountRuntime,
                    model: AppModel) -> Result<(String?, String?), Refusal> {
        let usable = rt.config.sharedFolders.filter { rt.folderIssues[$0.id] == nil }
        switch AttachCwd.resolve(cwd, share: share, folders: usable, shareRoot: rt.config.shareRoot,
                                 dataRoot: model.store.paths.root.path) {
        case .guest(let g): return .success((g, nil))
        case .home(let notice): return .success((nil, notice))
        case .ask(let snap):
            let shown = FolderPolicy.display(snap.realPath)
            let message = "当前目录「\(shown)」尚未共享给 \(rt.config.displayName)。请在终端进入该目录，运行 \(rt.id.cliAttachCommand) 确认共享（需要新版 cch），或在 cchouse 的「文件夹访问」里添加。"
            return .failure(Refusal(data: sharePrompt(snap, rt: rt, message: message)))
        case .unavailable:
            return .failure(Refusal(data: Self.cwdUnavailable))
        case .refuse(let m):
            return .failure(Refusal(data: ControlResponse.error(m, code: "folder_changed")))
        case .share(let snap):
            do {
                let count = rt.config.sharedFolders.count
                let f = try rt.shareFromTerminal(snap, approval: share)
                if rt.config.sharedFolders.count > count && rt.hasConnectedTerminal(in: self) {
                    return .success((f.guestMount, AttachCwd.reopenNotice))
                }
                model.showToast("已共享 \(FolderPolicy.display(snap.realPath)) → \(FolderPolicy.guestDisplay(f.guestMount))（来自终端）")
                return .success((f.guestMount, nil))
            } catch {
                return .failure(Refusal(data: ControlResponse.error("共享失败：\(error)", code: "share_failed")))
            }
        }
    }

    static func isGuestReadyForDirectAttach(_ rt: AccountRuntime) -> Bool {
        rt.vmState == .running && !rt.awaitingGuestStartup && rt.guestStartupError == nil
    }

    private func withRunningVM(_ rt: AccountRuntime, pending: PendingHandshake? = nil,
                               _ body: @escaping (Result<VZVirtualMachine, Error>) -> Void) {
        if let startupError = rt.guestStartupError {
            body(.failure(RuntimeError(startupError)))
            return
        }
        if Self.isGuestReadyForDirectAttach(rt), let vm = rt.vm {
            body(.success(vm))
            return
        }
        if rt.vmState == .stopped, let refusal = rt.powerControl.startRefusal {
            body(.failure(RuntimeError(refusal)))
            return
        }
        pending?.awaitingStart = true
        rt.start { result in
            pending?.awaitingStart = false
            switch result {
            case .success:
                if let startupError = rt.guestStartupError {
                    body(.failure(RuntimeError(startupError)))
                } else if Self.isGuestReadyForDirectAttach(rt), let vm = rt.vm {
                    body(.success(vm))
                } else {
                    body(.failure(RuntimeError(rt.lastError ?? "启动失败")))
                }
            case .failure(let error):
                body(.failure(error))
            }
        }
    }

    private static let sessionRefusal = ControlResponse.error("环境终端已取消或暂时不可用", code: "busy")
    private static let upgradeTimeoutRefusal = ControlResponse.error("环境正在更新系统组件，等待超时，请稍后重试", code: "timeout")

    private var effectiveHandshakeTimeout: TimeInterval {
        #if DEBUG
        if let override = handshakeTimeoutForTesting { return override }
        #endif
        return Self.defaultHandshakeTimeout
    }

    private var effectiveUpgradeMaxWait: TimeInterval {
        #if DEBUG
        if let override = upgradeHandshakeMaxWaitForTesting { return override }
        #endif
        return Self.upgradeHandshakeMaxWait
    }

    private var effectiveUpgradePollInterval: TimeInterval {
        #if DEBUG
        if let override = upgradePollIntervalForTesting { return override }
        #endif
        return min(effectiveHandshakeTimeout, 1.0)
    }

    private func scheduleHandshakeTimeout(for pending: PendingHandshake) {
        let now = ContinuousClock.now
        let baseTimeout = effectiveHandshakeTimeout
        let upgradeDeadline = now.advanced(by: .milliseconds(Int64(max(1, effectiveUpgradeMaxWait * 1000))))
        let pollInterval = max(0.01, effectiveUpgradePollInterval)
        scheduleHandshakeTimeoutTick(
            for: pending,
            remainingNormal: baseTimeout,
            baseTimeout: baseTimeout,
            wasUpgrading: pending.runtime.isUpgrading,
            lastTick: now,
            upgradeDeadline: upgradeDeadline,
            pollInterval: pollInterval
        )
    }

    private func scheduleHandshakeTimeoutTick(
        for pending: PendingHandshake,
        remainingNormal: TimeInterval,
        baseTimeout: TimeInterval,
        wasUpgrading: Bool,
        lastTick: ContinuousClock.Instant,
        upgradeDeadline: ContinuousClock.Instant,
        pollInterval: TimeInterval
    ) {
        let fd = pending.fd
        let step = min(max(0.01, remainingNormal), pollInterval)
        DispatchQueue.main.asyncAfter(deadline: .now() + step) { [weak self, weak pending] in
            guard let self, let pending, self.pendingHandshakes[fd] === pending else { return }
            let now = ContinuousClock.now
            if pending.runtime.isUpgrading {
                if now >= upgradeDeadline {
                    self.finish(fd, Self.upgradeTimeoutRefusal)
                    return
                }
                self.scheduleHandshakeTimeoutTick(
                    for: pending,
                    remainingNormal: baseTimeout,
                    baseTimeout: baseTimeout,
                    wasUpgrading: true,
                    lastTick: now,
                    upgradeDeadline: upgradeDeadline,
                    pollInterval: pollInterval
                )
                return
            }
            let nextRemaining: TimeInterval
            if wasUpgrading {
                // Upgrade finished: grant a fresh normal boot/handshake window.
                nextRemaining = baseTimeout
            } else {
                let elapsed = lastTick.duration(to: now)
                let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                nextRemaining = remainingNormal - elapsedSeconds
            }
            if nextRemaining <= 0 {
                self.finish(fd, Self.sessionRefusal)
                return
            }
            self.scheduleHandshakeTimeoutTick(
                for: pending,
                remainingNormal: nextRemaining,
                baseTimeout: baseTimeout,
                wasUpgrading: false,
                lastTick: now,
                upgradeDeadline: upgradeDeadline,
                pollInterval: pollInterval
            )
        }
    }

    func reserveSession(_ fd: Int32, _ rt: AccountRuntime, strict: Bool = false) -> PendingHandshake {
        let pending = PendingHandshake(fd: fd, runtime: rt)
        requests.insert(fd)
        pendingHandshakes[fd] = pending
        let account = rt.id
        rt.onExternalSessionsRevoked = { [weak self] in self?.cancelSessions(account) }
        rt.externalSessionOpened()
        let watchFD = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        if watchFD >= 0 {
            let watch = DispatchSource.makeReadSource(fileDescriptor: watchFD, queue: .main)
            watch.setCancelHandler { close(watchFD) }
            watch.setEventHandler { [weak self, weak pending] in
                guard let self, let pending, self.pendingHandshakes[fd] === pending else { return }
                // Legacy callers may have already queued stream bytes behind the request.
                if !strict {
                    var byte: UInt8 = 0
                    let count = recv(watchFD, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
                    if count > 0 { pending.clientWatch?.cancel(); return }
                    if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
                }
                self.finish(fd, Self.sessionRefusal)
            }
            pending.clientWatch = watch
            watch.resume()
        }
        scheduleHandshakeTimeout(for: pending)
        return pending
    }

    private func cancelSessions(_ account: AccountID) {
        for (fd, pending) in Array(pendingHandshakes) where pending.runtime.id == account {
            // If `withRunningVM` is awaiting `rt.start`'s completion and no lifecycle refusal blocked
            // the account, let `rt.start` deliver its specific `start_failed` error instead of
            // preempting it with a generic `busy` refusal during start's error teardown.
            if pending.awaitingStart && pending.runtime.lifecycleRefusal == nil { continue }
            finish(fd, Self.sessionRefusal)
        }
        for item in live.values where item.account == account {
            item.pasteToken = nil
            item.bridge.cancel()
        }
        for (fd, work) in Array(imagePasteWork) where work.session.account == account {
            finish(fd, Self.imageDisposition("cancelled", notice: "当前环境状态暂不支持粘贴图片"))
        }
    }

    private func checkSession(_ pending: PendingHandshake, instance: ObjectIdentifier? = nil) -> Bool {
        guard pendingHandshakes[pending.fd] === pending else { return false }
        let rt = pending.runtime
        guard rt.lifecycleRefusal == nil, instance == nil || (rt.vm.map(ObjectIdentifier.init) == instance && rt.vmState == .running) else {
            finish(pending.fd, Self.sessionRefusal)
            return false
        }
        return true
    }

    private func connectGuest(_ pending: PendingHandshake, port: UInt32,
                              ready: @escaping (VZVirtualMachine, VZVirtioSocketConnection) -> Void) {
        let rt = pending.runtime
        withRunningVM(rt, pending: pending) { result in
            guard self.checkSession(pending) else { return }
            switch result {
            case .failure(let error):
                self.finish(pending.fd, ControlResponse.error(UserErrorFormatter.message(error), code: "start_failed"))
            case .success(let vm):
                self.dialGuest(pending, vm: vm, port: port, attempts: 60, ready: ready)
            }
        }
    }

    private func dialGuest(_ pending: PendingHandshake, vm: VZVirtualMachine, port: UInt32, attempts: Int,
                           ready: @escaping (VZVirtualMachine, VZVirtioSocketConnection) -> Void) {
        guard checkSession(pending, instance: ObjectIdentifier(vm)) else { return }
        Vsock.connect(vm, port: port) { result in
            guard self.checkSession(pending, instance: ObjectIdentifier(vm)) else {
                if case .success(let connection) = result { connection.close() }
                return
            }
            switch result {
            case .success(let connection):
                pending.connection = GuestSocket(connection.fileDescriptor, release: { connection.close() })
                ready(vm, connection)
            case .failure where attempts > 1:
                self.retryDial(pending, vm: vm, port: port, attempts: attempts - 1, ready: ready)
            case .failure:
                self.finish(pending.fd, ControlResponse.error("环境终端服务不可用", code: "guest_unavailable"))
            }
        }
    }

    private func retryDial(_ pending: PendingHandshake, vm: VZVirtualMachine, port: UInt32, attempts: Int,
                           ready: @escaping (VZVirtualMachine, VZVirtioSocketConnection) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak pending, weak vm] in
            guard let self, let pending, let vm else { return }
            self.dialGuest(pending, vm: vm, port: port, attempts: attempts, ready: ready)
        }
    }

    typealias FDWrite = @Sendable (Int32, UnsafeRawPointer, Int) -> Int

    static func sendPTYOpen(_ frame: Data, to fd: Int32,
                            write: @escaping FDWrite = { Darwin.write($0, $1, $2) },
                            completion: @escaping @MainActor (Int32?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            // Bound the wait on an unresponsive guest while the OPEN handshake is pending.
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            let size = socklen_t(MemoryLayout<timeval>.size)
            let error: Int32?
            if setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0 {
                _ = fcntl(fd, F_SETNOSIGPIPE, 1)
                let writeError = writeAll(frame, to: fd, write: write)
                timeout.tv_sec = 0
                let reset = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
                error = writeError ?? (reset < 0 ? errno : nil)
            } else {
                error = errno
            }
            DispatchQueue.main.async { completion(error) }
        }
    }

    nonisolated private static func writeAll(_ data: Data, to fd: Int32, write: FDWrite) -> Int32? {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                if count == 0 { return EIO }
                offset += count
            }
            return nil
        }
    }

    private func bridge(_ pending: PendingHandshake, response: Data, prefix: Data = Data(), isPTY: Bool = false,
                        pasteToken: String? = nil, bootID: String? = nil) {
        let fd = pending.fd, rt = pending.runtime
        guard pendingHandshakes[fd] === pending, let conn = pending.connection else { return }
        requests.remove(fd)
        pendingHandshakes.removeValue(forKey: fd)
        pending.connection = nil
        pending.clientWatch?.cancel()
        let key = UUID()
        let bridge = FDBridge(fd, conn.fileDescriptor, keepAlive: [conn], response: response,
                              guestPrefix: prefix, filterPTY: isPTY) { [weak self] in
            DispatchQueue.main.async {
                conn.close()
                close(fd)
                rt.externalSessionClosed()
                if let self, let session = self.live.removeValue(forKey: key) {
                    for (fd, work) in Array(self.imagePasteWork) where work.session === session {
                        self.finish(fd, Self.imageDisposition("cancelled"))
                    }
                }
                self?.finishDrain()
            }
        }
        live[key] = LiveSession(account: rt.id, bridge: bridge, isPTY: isPTY, bootID: bootID, pasteToken: pasteToken)
        bridge.start()
    }
}

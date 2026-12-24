import CCHCore
import Darwin
import Foundation

public enum ClientError: Error, CustomStringConvertible {
    case notRunning, io(String), server(String, code: String?)
    case socketPathTooLong(path: String, bytes: Int, limit: Int)
    case accountAmbiguous([AccountID])
    /// `attach` from a directory not shared with the account yet (`folder_unshared`): ask, then retry.
    case folderUnshared(path: String, identity: FolderIdentity, readOnly: Bool, interruptWarning: Bool, message: String)
    public var description: String {
        switch self {
        case .notRunning: return "cchouse 未运行，请先打开 cchouse.app"
        case .io(let s): return s
        case .server(let m, _): return m
        case .socketPathTooLong(let path, let bytes, let limit):
            return "运行通信路径过长（\(bytes) 字节，超过系统 \(limit) 字节上限）：\(path)。请改用更短的 CCHOUSE_HOME 目录（如 /tmp/cch）。"
        case .accountAmbiguous(let accounts):
            let hint = "请用 -a 指定环境 ID。"
            if accounts.isEmpty { return hint }
            return hint + "可选环境：" + accounts.map(\.rawValue).joined(separator: "、")
        case .folderUnshared(_, _, _, _, let m): return m
        }
    }
}

/// One control.sock connection: request line → response line → (optional) upgraded stream.
public final class ControlConnection {
    public let fd: Int32
    let connectedPath: String

    public init(path: String, expectedPeerPID: pid_t? = nil) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.io("无法创建本地通信连接：\(String(cString: strerror(errno)))") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let limit = MemoryLayout.size(ofValue: addr.sun_path)
        guard let connectPath = Self.resolveConnectPath(path, limit: limit) else {
            close(fd)
            throw ClientError.socketPathTooLong(path: path, bytes: path.utf8.count, limit: limit)
        }
        let bytes = Array(connectPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if rc != 0 {
            let e = errno
            close(fd)
            if e == ENOENT || e == ECONNREFUSED { throw ClientError.notRunning }
            throw ClientError.io("无法连接到 cchouse.app：\(String(cString: strerror(e)))")
        }
        if let expectedPeerPID {
            var peer = pid_t()
            var size = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0, peer == expectedPeerPID else {
                close(fd)
                throw ClientError.io("当前运行的 cchouse.app 进程与预期不匹配")
            }
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        self.fd = fd
        self.connectedPath = connectPath
    }

    private static func resolveConnectPath(_ path: String, limit: Int) -> String? {
        if path.utf8.count < limit { return path }
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        let name = url.lastPathComponent
        if let resolved = realpath(parent, nil) {
            defer { free(resolved) }
            let base = String(cString: resolved)
            let candidate = (base.hasSuffix("/") ? base : base + "/") + name
            if candidate.utf8.count < limit { return candidate }
        }
        if !DevBuild.current {
            let linkDir = CCHPaths.convenienceRunLink.path
            var targetStat = stat(), linkStat = stat()
            if stat(parent, &targetStat) == 0, stat(linkDir, &linkStat) == 0,
               targetStat.st_dev == linkStat.st_dev, targetStat.st_ino == linkStat.st_ino {
                let candidate = (linkDir.hasSuffix("/") ? linkDir : linkDir + "/") + name
                if candidate.utf8.count < limit { return candidate }
            }
        }
        return nil
    }

    /// Tries each candidate path, preserving connection errors when the other paths are unavailable.
    public static func open(candidates: [String], expectedPeerPID: pid_t? = nil) throws -> ControlConnection {
        var last: Error = ClientError.notRunning
        for p in candidates {
            do {
                return try ControlConnection(path: p, expectedPeerPID: expectedPeerPID)
            } catch ClientError.notRunning {
                continue
            } catch {
                last = error
            }
        }
        throw last
    }

    /// Retries while the app is still booting (`ClientError.notRunning`), rethrowing any other error immediately.
    public static func waitUntilRunning<Connection>(
        attempts: Int = 60,
        intervalMicroseconds: useconds_t = 250_000,
        sleep: (useconds_t) -> Void = { _ = usleep($0) },
        attempt: () throws -> Connection
    ) throws -> Connection? {
        for _ in 0..<attempts {
            sleep(intervalMicroseconds)
            do {
                return try attempt()
            } catch ClientError.notRunning {
                continue
            }
        }
        return nil
    }

    deinit { close(fd) }

    public func send(_ data: Data) throws {
        guard IO.writeAll(fd, data) else { throw ClientError.io("无法向 cchouse.app 发送请求，请确认应用正在运行") }
    }

    /// Reads exactly one response line without consuming the upgraded stream behind it.
    public func readResponse(timeout: TimeInterval? = nil, onWait: (() -> Void)? = nil) throws -> ControlResponse.Parsed {
        var line = Data()
        var b: UInt8 = 0
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline = timeout.map { started + UInt64($0 * 1_000_000_000) }
        let hintDeadline = started + UInt64(AttachHint.delay * 1_000_000_000)
        var hint = onWait
        while line.count < 1 << 20 {
            let now = DispatchTime.now().uptimeNanoseconds
            if let deadline, now >= deadline { throw ClientError.io("等待 cchouse 响应超时") }
            if let pending = hint, now >= hintDeadline { hint = nil; pending() }
            let wake = hint == nil ? deadline : min(deadline ?? .max, hintDeadline)
            if let wake {
                if now >= wake { continue }
                var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let result = poll(&pollFD, 1, Int32((wake - now + 999_999) / 1_000_000))
                if result < 0 && errno == EINTR { continue }
                if result == 0 { continue }
                guard result > 0 else { throw ClientError.io("无法等待 cchouse 响应") }
            }
            let n = recv(fd, &b, 1, wake == nil ? 0 : MSG_DONTWAIT)
            if n < 0 && errno == EINTR { continue }
            if n < 0 && errno == EAGAIN && wake != nil { continue }
            if n <= 0 { throw ClientError.io("cchouse 关闭了连接") }
            if b == 0x0A { return try Self.parseResponse(line) }
            line.append(b)
        }
        throw ClientError.io("cchouse 响应超过长度限制")
    }

    private static func parseResponse(_ line: Data) throws -> ControlResponse.Parsed {
        guard let r = ControlResponse.parse(line) else { throw ClientError.io("无法解析 cchouse 的响应") }
        if !r.ok {
            if r.code == "folder_unshared", let path = r.folderPath, let identity = r.shareToken.flatMap(AttachShare.identity(token:)) {
                throw ClientError.folderUnshared(path: path, identity: identity, readOnly: r.shareReadOnly == true,
                                                 interruptWarning: r.shareInterruptWarning == true,
                                                 message: r.error ?? "当前目录未共享")
            }
            if r.code == PluginControlError.accountAmbiguous.rawValue {
                throw ClientError.accountAmbiguous((r.ambiguousAccounts ?? []).compactMap(AccountID.init))
            }
            throw ClientError.server(r.error ?? "失败", code: r.code)
        }
        return r
    }

    public func request(_ req: ControlRequest, timeout: TimeInterval? = nil,
                        onWait: (() -> Void)? = nil) throws -> ControlResponse.Parsed {
        try send(req.line())
        return try readResponse(timeout: timeout, onWait: onWait)
    }
}

public enum IO {
    @discardableResult
    public static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var off = 0
            while off < raw.count {
                let n = write(fd, base + off, raw.count - off)
                if n > 0 {
                    off += n
                    continue
                }
                if n < 0 && errno == EINTR { continue }
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let rc = poll(&pfd, 1, -1)
                    if rc < 0 && errno == EINTR { continue }
                    if rc <= 0 { return false }
                    if pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 &&
                        pfd.revents & Int16(POLLOUT) == 0 {
                        return false
                    }
                    continue
                }
                return false
            }
            return true
        }
    }

    /// Blocking read; nil on EOF / error.
    public static func read(_ fd: Int32, max: Int = 64 * 1024) -> Data? {
        var buf = [UInt8](repeating: 0, count: max)
        while true {
            let n = Darwin.read(fd, &buf, max)
            if n < 0 && errno == EINTR { continue }
            return n > 0 ? Data(buf[0..<n]) : nil
        }
    }
}

/// Owns the termios and the mode state actually delivered to the local renderer.
public final class RawTTY {
    private let input: Int32
    private let output: Int32
    private var saved: termios?
    private var modes = TerminalEscapeFilter()

    init(input: Int32, output: Int32) {
        self.input = input
        self.output = output
    }

    func enable() {
        guard isatty(input) == 1, saved == nil else { return }
        var original = termios()
        guard tcgetattr(input, &original) == 0 else { return }
        var raw = original
        cfmakeraw(&raw)
        if tcsetattr(input, TCSAFLUSH, &raw) == 0 { saved = original }
    }

    func track(_ delivered: Data) {
        guard saved != nil, isatty(output) == 1 else { return }
        _ = modes.feed(delivered)
    }

    func restore() {
        guard var original = saved else { return }
        saved = nil
        _ = tcsetattr(input, TCSANOW, &original)
        if isatty(output) == 1 {
            _ = CLIOutput.write(modes.resetSequence(), to: output)
        } else {
            let tty = open("/dev/tty", O_WRONLY | O_CLOEXEC | O_NOCTTY | O_NONBLOCK)
            guard tty >= 0 else { return }
            defer { close(tty) }
            _ = CLIOutput.write(modes.resetSequence(), to: tty)
        }
    }

    public static func size() -> (cols: Int, rows: Int) {
        var ws = winsize()
        for f in [STDOUT_FILENO, STDIN_FILENO, STDERR_FILENO] where ioctl(f, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 {
            return (Int(ws.ws_col), Int(ws.ws_row))
        }
        return (80, 24)
    }
}

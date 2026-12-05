import CCHCore
import Darwin
import Foundation

public enum ClientError: Error, CustomStringConvertible {
    case notRunning, io(String), server(String, code: String?)
    /// `attach` from a directory not shared with the account yet (`folder_unshared`): ask, then retry.
    case folderUnshared(path: String, identity: FolderIdentity, message: String)
    public var description: String {
        switch self {
        case .notRunning: return "cchouse 未运行（找不到 control.sock）"
        case .io(let s): return s
        case .server(let m, _): return m
        case .folderUnshared(_, _, let m): return m
        }
    }
}

/// One control.sock connection: request line → response line → (optional) upgraded stream.
public final class ControlConnection {
    public let fd: Int32

    public init(path: String, expectedPeerPID: pid_t? = nil) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.io("socket: \(String(cString: strerror(errno)))") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); throw ClientError.io("socket 路径过长") }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if rc != 0 {
            let e = errno
            close(fd)
            if e == ENOENT || e == ECONNREFUSED { throw ClientError.notRunning }
            throw ClientError.io("连接 \(path) 失败：\(String(cString: strerror(e)))")
        }
        if let expectedPeerPID {
            var peer = pid_t()
            var size = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0, peer == expectedPeerPID else {
                close(fd)
                throw ClientError.io("control.sock does not belong to the candidate App")
            }
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        self.fd = fd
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

    deinit { close(fd) }

    public func send(_ data: Data) throws {
        guard IO.writeAll(fd, data) else { throw ClientError.io("写入 control.sock 失败") }
    }

    /// Reads exactly one response line without consuming the upgraded stream behind it.
    public func readResponse() throws -> ControlResponse.Parsed {
        var line = Data()
        var b: UInt8 = 0
        while line.count < 1 << 20 {
            let n = read(fd, &b, 1)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { throw ClientError.io("cchouse 关闭了连接") }
            if b == 0x0A { break }
            line.append(b)
        }
        guard let r = ControlResponse.parse(line) else { throw ClientError.io("无法解析 cchouse 的响应") }
        if !r.ok {
            if r.code == "folder_unshared", let path = r.folderPath, let identity = r.shareToken.flatMap(AttachShare.identity(token:)) {
                throw ClientError.folderUnshared(path: path, identity: identity, message: r.error ?? "当前目录未共享")
            }
            throw ClientError.server(r.error ?? "失败", code: r.code)
        }
        return r
    }

    public func request(_ req: ControlRequest) throws -> ControlResponse.Parsed {
        try send(req.line())
        return try readResponse()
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
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                if n <= 0 { return false }
                off += n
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

/// Raw-mode guard for the controlling terminal; restores on `restore()` (idempotent) and on fatal signals.
public final class RawTTY {
    private static var saved: termios?
    private static let fd = STDIN_FILENO

    public static func enable() {
        guard isatty(fd) == 1, saved == nil else { return }
        var t = termios()
        guard tcgetattr(fd, &t) == 0 else { return }
        saved = t
        var raw = t
        cfmakeraw(&raw)
        tcsetattr(fd, TCSAFLUSH, &raw)
        atexit { RawTTY.restore() }
        for s in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
            signal(s) { sig in RawTTY.restore(); signal(sig, SIG_DFL); raise(sig) }
        }
    }

    public static func restore() {
        guard var t = saved else { return }
        tcsetattr(fd, TCSAFLUSH, &t)
        saved = nil
    }

    public static func size() -> (cols: Int, rows: Int) {
        var ws = winsize()
        for f in [STDOUT_FILENO, STDIN_FILENO, STDERR_FILENO] where ioctl(f, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 {
            return (Int(ws.ws_col), Int(ws.ws_row))
        }
        return (80, 24)
    }
}

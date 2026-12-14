import CCHCore
import Darwin
import Foundation

public enum ClipboardPasteResult: Equatable, Sendable {
    case passthrough
    case ready(notice: String? = nil)
    case cancelled(notice: String?)
}

extension ControlConnection {
    /// Use the same App instance as the upgraded socket, even when discovery has multiple candidates.
    public func clipboardPasteHandler(account: AccountID, token: String) -> @Sendable () -> ClipboardPasteResult {
        let path = connectedPath
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        let verifiedPID = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 && pid > 0 ? pid : nil
        return {
            guard let verifiedPID else { return .cancelled(notice: "无法确认图片粘贴会话") }
            do {
                let connection = try ControlConnection(path: path, expectedPeerPID: verifiedPID)
                let reply = try connection.request(.pasteClipboardImage(account, pasteToken: token), timeout: 120)
                switch reply.disposition {
                case "passthrough": return .passthrough
                case "ready": return .ready(notice: reply.notice)
                case "cancelled": return .cancelled(notice: reply.notice)
                default: return .cancelled(notice: "图片粘贴响应无效")
                }
            } catch {
                return .cancelled(notice: "图片粘贴请求未完成")
            }
        }
    }
}

/// A worker holds the pipe alive until it has posted its result, even if the PTY exits first.
final class PasteWakePipe: @unchecked Sendable {
    let readFD: Int32
    private let writeFD: Int32
    private let lock = NSLock()
    private var result: ClipboardPasteResult?

    init?() {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return nil }
        for fd in fds {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                fds.forEach { close($0) }
                return nil
            }
        }
        readFD = fds[0]
        writeFD = fds[1]
    }

    deinit { close(readFD); close(writeFD) }

    func perform(_ handler: @escaping @Sendable () -> ClipboardPasteResult) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let reply = handler()
            lock.withLock { result = reply }
            var byte: UInt8 = 1
            while write(writeFD, &byte, 1) < 0 && errno == EINTR {}
        }
    }

    func take() -> ClipboardPasteResult? {
        var byte: UInt8 = 0
        guard read(readFD, &byte, 1) == 1 else { return nil }
        return lock.withLock {
            defer { result = nil }
            return result
        }
    }
}

import Darwin
import Foundation

/// `flock(LOCK_EX | LOCK_NB)` on `run/app.lock`: one cchouse per data root. The descriptor stays open
/// for the life of the owner; the kernel drops the lock when the process exits or crashes.
final class InstanceLock {
    struct Busy: Error, CustomStringConvertible {
        var description: String { "另一个 cchouse 正在使用这个数据目录" }
    }

    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    static func acquire(_ url: URL) throws -> InstanceLock {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let e = errno
            close(fd)
            if e == EWOULDBLOCK { throw Busy() }
            throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
        return InstanceLock(fd: fd)
    }

    deinit { close(fd) }
}

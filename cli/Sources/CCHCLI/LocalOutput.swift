import Darwin
import Foundation

/// Capture every original status before setting any flag: the descriptors can refer to the
/// same open file description, especially stdout/stderr redirected to one terminal.
struct NonBlockingFDs {
    let saved: [(fd: Int32, flags: Int32)]

    init(_ fds: [Int32]) throws {
        saved = Set(fds).map { ($0, fcntl($0, F_GETFL)) }
        guard saved.allSatisfy({ $0.flags >= 0 }) else { throw ClientError.io("无法读取本地 I/O 标志") }
        for item in saved where item.flags & O_NONBLOCK == 0 {
            guard fcntl(item.fd, F_SETFL, item.flags | O_NONBLOCK) == 0 else {
                restore()
                throw ClientError.io("无法启用非阻塞本地 I/O")
            }
        }
    }

    func restore() {
        for item in saved where item.flags & O_NONBLOCK == 0 {
            _ = fcntl(item.fd, F_SETFL, item.flags)
        }
    }
}

public enum CLIOutput {
    public static func diagnostic(_ message: String, to fd: Int32 = STDERR_FILENO) {
        _ = write(diagnosticData(message), to: fd)
    }

    static func diagnosticData(_ message: String) -> Data {
        let printable = message.unicodeScalars.filter { $0.value == 0x0A || $0.properties.generalCategory != .control }
        return Data("cch: \(String(String.UnicodeScalarView(printable)))\n".utf8)
    }

    @discardableResult
    public static func write(_ data: Data, to fd: Int32) -> Bool {
        guard let flags = try? NonBlockingFDs([fd]) else { return false }
        defer { flags.restore() }
        let deadline = DispatchTime.now().uptimeNanoseconds + 150_000_000
        return data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { return false }
                let n = Darwin.write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                if n > 0 { offset += n; continue }
                if n < 0 && errno == EINTR { continue }
                guard n < 0 && errno == EAGAIN else { return false }
                var item = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let rc = poll(&item, 1, Int32((deadline - now + 999_999) / 1_000_000))
                if rc < 0 && errno == EINTR { continue }
                if rc <= 0 { return false }
            }
            return true
        }
    }
}

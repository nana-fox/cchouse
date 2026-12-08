import CCHCore
import Darwin
import Foundation

/// Performs only OPEN2 admission. The bridge takes ownership of all remaining stream bytes.
enum PTYHandshake {
    struct Accepted: Sendable {
        let opened: PTYFrame.Opened
        let prefix: Data
    }

    struct Failure: Error, Equatable {
        let code: String
        let message: String

        static let unsupported = Self(code: "unsupported", message: "账号环境协议版本或所需能力不匹配，请升级并重启账号")
        static let unavailable = Self(code: "cwd_unavailable", message: "共享目录实例已变化，请重试")
        static let timeout = Self(code: "busy", message: "账号环境终端服务响应超时或已断开")
    }

    static func run(fd: Int32, open: PTYFrame.Open2, timeout: TimeInterval = 5) -> Result<Accepted, Failure> {
        do {
            let frame = try open.frame().encoded()
            let writeDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
            let written = frame.withUnsafeBytes { raw -> Bool in
                var offset = 0
                while offset < raw.count {
                    guard wait(fd, for: POLLOUT, until: writeDeadline) else { return false }
                    let n = send(fd, raw.baseAddress! + offset, raw.count - offset, MSG_DONTWAIT)
                    if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                    guard n > 0 else { return false }
                    offset += n
                }
                return true
            }
            guard written else { return .failure(.timeout) }
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
            var decoder = PTYFrameDecoder()
            var bytes = [UInt8](repeating: 0, count: 64 * 1024)
            while wait(fd, for: POLLIN, until: deadline) {
                let n = recv(fd, &bytes, bytes.count, MSG_DONTWAIT)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard n > 0 else { break }
                decoder.append(Data(bytes.prefix(n)))
                guard let first = try decoder.nextFrame(maxPayload: 64 * 1024) else { continue }
                if first.kind == .error {
                    guard let error = try? first.decode(PTYFrame.ErrorPayload.self) else {
                        return .failure(.unsupported)
                    }
                    return .failure(Failure(code: error.code ?? "unsupported", message: error.message))
                }
                guard first.kind == .opened, let opened = try? first.decode(PTYFrame.Opened.self),
                      opened.supports(open.requiredCaps) else { return .failure(.unsupported) }
                if case .hostPath(_, _, let boot, _, _) = open.cwd, opened.guestdBootID != boot {
                    return .failure(.unavailable)
                }
                return .success(Accepted(opened: opened, prefix: decoder.takeBufferedBytes()))
            }
            return .failure(.timeout)
        } catch {
            return .failure(.unsupported)
        }
    }

    private static func wait(_ fd: Int32, for event: Int32, until deadline: UInt64) -> Bool {
        var item = pollfd(fd: fd, events: Int16(event), revents: 0)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return false }
            let rc = poll(&item, 1, Int32((deadline - now + 999_999) / 1_000_000))
            if rc < 0 && errno == EINTR { continue }
            return rc > 0
        }
    }
}

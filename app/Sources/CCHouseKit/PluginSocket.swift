import CCHCore
import Darwin
import Foundation

/// A nonblocking socket with serialized close and syscalls. Poll results are only hints: actual
/// reads/writes recheck ownership under the lock, so a reused fd cannot revive a revoked stream.
final class PluginSocket: @unchecked Sendable {
    enum Failure: Error { case closed, io, timeout, malformed }

    private let lock = NSLock()
    private var fd: Int32
    private let release: (Int32) -> Void

    init(_ fd: Int32, release: @escaping (Int32) -> Void = { Darwin.close($0) }) throws {
        self.fd = fd
        self.release = release
        guard fd >= 0 else { throw Failure.io }
        var yes: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
        else {
            close()
            throw Failure.io
        }
    }

    deinit { close() }

    func close() {
        lock.withLock {
            guard fd >= 0 else { return }
            Darwin.shutdown(fd, SHUT_RDWR)
            release(fd)
            fd = -1
        }
    }

    func withFD<T>(_ action: (Int32) throws -> T) throws -> T {
        try lock.withLock {
            guard fd >= 0 else { throw Failure.closed }
            return try action(fd)
        }
    }

    private func wait(for events: Int16, deadline: ContinuousClock.Instant) throws {
        let fd = try withFD { $0 }
        let remaining = ContinuousClock.now.duration(to: deadline).components
        guard remaining.seconds >= 0, remaining.attoseconds >= 0 else { throw Failure.timeout }
        let ms = remaining.seconds > 0 ? 100 : max(1, min(100, Int(remaining.attoseconds / 1_000_000_000_000_000)))
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        if poll(&descriptor, 1, Int32(ms)) < 0 && errno != EINTR { throw Failure.io }
    }

    func receive(upTo limit: Int, by deadline: ContinuousClock.Instant, peek: Bool = false) throws -> Data {
        guard limit > 0 else { return Data() }
        var data = Data(count: limit)
        while true {
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            let count = try withFD { fd in
                try data.withUnsafeMutableBytes { raw in
                    let n = recv(fd, raw.baseAddress!, limit, peek ? MSG_PEEK : 0)
                    if n >= 0 { return n }
                    if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return -1 }
                    throw Failure.io
                }
            }
            if count >= 0 { data.count = count; return data }
            try wait(for: Int16(POLLIN), deadline: deadline)
        }
    }

    func write(_ data: Data, by deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(15))) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                guard ContinuousClock.now < deadline else { throw Failure.timeout }
                let n = try withFD { fd in
                    let n = send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                    if n > 0 { return n }
                    if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { return 0 }
                    throw Failure.io
                }
                if n == 0 { try wait(for: Int16(POLLOUT), deadline: deadline) }
                offset += n
            }
        }
    }

    static func bindLoopback(port: UInt16) throws -> (socket: PluginSocket, port: UInt16) {
        let socket = try PluginSocket(Darwin.socket(AF_INET, SOCK_STREAM, 0))
        return try socket.withFD { fd in
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = try withUnsafeMutablePointer(to: &addr) {
                try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    if Darwin.bind(fd, address, len) != 0 {
                        // Darwin permits a reused specific address over a live wildcard listener.
                        // Require refusal from loopback before retrying a bind blocked by TIME_WAIT.
                        guard errno == EADDRINUSE, port != 0,
                              refusedConnection(to: address, length: len) else { throw PluginControlError.portInUse }
                        var yes: Int32 = 1
                        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0,
                              Darwin.bind(fd, address, len) == 0 else { throw PluginControlError.portInUse }
                    }
                    return getsockname(fd, address, &len)
                }
            }
            guard result == 0 else { throw PluginControlError.portInUse }
            return (socket, UInt16(bigEndian: addr.sin_port))
        }
    }

    private static func refusedConnection(to address: UnsafePointer<sockaddr>, length: socklen_t) -> Bool {
        let probe = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard probe >= 0 else { return false }
        defer { Darwin.close(probe) }
        guard fcntl(probe, F_SETFD, FD_CLOEXEC) == 0, fcntl(probe, F_SETFL, O_NONBLOCK) == 0,
              Darwin.connect(probe, address, length) != 0 else { return false }
        if errno == ECONNREFUSED { return true }
        guard errno == EINPROGRESS else { return false }
        var ready = pollfd(fd: probe, events: Int16(POLLOUT), revents: 0)
        // Even a refused loopback connect can report EINPROGRESS until the SYN is processed.
        // Bound the probe so port conflicts cannot stall the listener's revocation domain.
        guard poll(&ready, 1, 5) == 1 else { return false }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(probe, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && error == ECONNREFUSED
    }
}

/// Keeps only a small receive buffer. Exact header reads use peek so a bodyless reply never
/// consumes bytes past its header terminator. All body reads deliver whatever is available now.
final class PluginSocketReader {
    private static let block = 16 * 1024
    private let socket: PluginSocket
    private var buffered = Data()

    init(_ socket: PluginSocket) { self.socket = socket }

    func read(upTo count: Int, by deadline: ContinuousClock.Instant) throws -> Data {
        if buffered.isEmpty { return try socket.receive(upTo: min(count, Self.block), by: deadline) }
        let prefix = Data(buffered.prefix(count))
        buffered.removeFirst(prefix.count)
        return prefix
    }

    func readExactly(_ count: Int, by deadline: ContinuousClock.Instant) throws -> Data {
        var result = Data()
        while result.count < count {
            let bytes = try read(upTo: count - result.count, by: deadline)
            guard !bytes.isEmpty else { throw PluginSocket.Failure.malformed }
            result.append(bytes)
        }
        return result
    }

    func line(limit: Int, by deadline: ContinuousClock.Instant, exact: Bool = false) throws -> Data {
        guard limit > 0 else { throw PluginSocket.Failure.malformed }
        var line = Data()
        while true {
            let remaining = limit - line.count
            guard remaining > 0 else { throw PluginSocket.Failure.malformed }
            if buffered.isEmpty {
                if exact {
                    let available = try socket.receive(upTo: min(remaining, Self.block), by: deadline, peek: true)
                    guard !available.isEmpty else { throw PluginSocket.Failure.closed }
                    let toRead = available.firstIndex(of: 10).map { $0 + 1 } ?? available.count
                    buffered = try socket.receive(upTo: toRead, by: deadline)
                } else {
                    buffered = try socket.receive(upTo: Self.block, by: deadline)
                }
                guard !buffered.isEmpty else { throw PluginSocket.Failure.closed }
            }
            let newline = buffered.firstIndex(of: 10)
            let count = newline.map { buffered.distance(from: buffered.startIndex, to: $0) + 1 } ?? buffered.count
            guard count <= remaining else { throw PluginSocket.Failure.malformed }
            line.append(buffered.prefix(count))
            buffered.removeFirst(count)
            if newline != nil { return line }
        }
    }

    func httpLine(limit: Int, by deadline: ContinuousClock.Instant, exact: Bool = false) throws -> Data {
        let wire = try line(limit: limit, by: deadline, exact: exact)
        guard wire.count >= 2, wire.suffix(2).elementsEqual([13, 10]) else { throw PluginSocket.Failure.malformed }
        let bytes = wire.dropLast(2)
        guard !bytes.contains(13) else { throw PluginSocket.Failure.malformed }
        return Data(bytes)
    }

    func headers(budget: Int, by deadline: ContinuousClock.Instant, exact: Bool = false) throws -> [PluginHTTP.Header] {
        var remaining = budget
        var headers: [PluginHTTP.Header] = []
        while true {
            let line = try httpLine(limit: remaining, by: deadline, exact: exact)
            if line.isEmpty { return headers }
            guard headers.count < 64 else { throw PluginSocket.Failure.malformed }
            headers.append(try PluginHTTP.Header(line: line))
            remaining -= line.count + 2
        }
    }
}

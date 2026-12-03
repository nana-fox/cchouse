import Foundation
import Network

/// A plain-http origin on 127.0.0.1 that serves one file with ETag / Last-Modified and byte ranges, so the real
/// URLSession produces genuine resume data and resumes with `Range: bytes=N-`. A full (non-Range) GET sends only
/// the first `head` bytes, then stalls (the client cancels) or drops the connection (a lost transfer).
final class RangeOrigin: @unchecked Sendable {
    enum AfterHead { case stall, drop }

    struct Request: Equatable {
        let path: String
        let range: String?
        /// Body bytes this response handed to the socket.
        var sent: Int
    }

    let body: Data
    let head: Int
    let afterHead: AfterHead
    /// When set, a GET of `path` answers `302 Found` to this location instead of serving the file.
    let redirect: String?
    static let path = "/cchouse-base.tar.zst"
    private(set) var port: UInt16 = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "cch.range-origin")
    private let lock = NSLock()
    private var _requests: [Request] = []
    private var connections: [NWConnection] = []

    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return _requests }

    init(body: Data, head: Int, afterHead: AfterHead, redirect: String? = nil) throws {
        self.body = body
        self.head = head
        self.afterHead = afterHead
        self.redirect = redirect
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 10)
        port = listener.port?.rawValue ?? 0
    }

    var url: String { "http://127.0.0.1:\(port)\(Self.path)" }

    func stop() {
        listener.cancel()
        lock.lock(); let open = connections; connections = []; lock.unlock()
        open.forEach { $0.cancel() }
    }

    private func accept(_ c: NWConnection) {
        lock.lock(); connections.append(c); lock.unlock()
        c.start(queue: queue)
        readHeader(c, Data())
    }

    private func readHeader(_ c: NWConnection, _ got: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = got
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(c, header: String(decoding: buf[..<end.lowerBound], as: UTF8.self))
            } else if !done, error == nil {
                self.readHeader(c, buf)
            }
        }
    }

    private func respond(_ c: NWConnection, header: String) {
        let path = header.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        if let redirect, path == Self.path {
            lock.lock(); _requests.append(Request(path: path, range: nil, sent: 0)); lock.unlock()
            let head = "HTTP/1.1 302 Found\r\nLocation: \(redirect)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            c.send(content: Data(head.utf8), contentContext: .finalMessage, isComplete: true, completion: .idempotent)
            return
        }
        let range = header.split(separator: "\r\n").dropFirst().compactMap { line -> String? in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "range" else { return nil }
            return parts[1].trimmingCharacters(in: .whitespaces)
        }.first
        let validators = "ETag: \"cch-range-origin\"\r\nLast-Modified: Tue, 01 Dec 2026 00:00:00 GMT\r\nAccept-Ranges: bytes\r\n"
        var status = "200 OK", from = 0
        if let range, range.hasPrefix("bytes="), range.hasSuffix("-"),
           let start = Int(range.dropFirst(6).dropLast()), start < body.count {
            status = "206 Partial Content"
            from = start
        }
        var head = "HTTP/1.1 \(status)\r\nContent-Type: application/octet-stream\r\nContent-Length: \(body.count - from)\r\n"
            + validators + "Connection: close\r\n"
        if from > 0 { head += "Content-Range: bytes \(from)-\(body.count - 1)/\(body.count)\r\n" }
        head += "\r\n"
        // Only a full GET is cut short; a ranged one is the resumed transfer and runs to the end.
        let partial = range == nil
        let chunk = partial ? body.prefix(self.head) : body[from...]
        lock.lock(); _requests.append(Request(path: path, range: range, sent: chunk.count)); lock.unlock()
        c.send(content: Data(head.utf8) + chunk, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            if !partial { c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent) }
            else if self.afterHead == .drop { c.cancel() }
        })
    }
}

import CCHCore
import Darwin
import Foundation

/// One accept queue and one connection budget for all account loopback listeners.
private final class PluginAcceptQueue: @unchecked Sendable {
    static let shared = PluginAcceptQueue()
    private let queue = kqueue()
    private let lock = NSLock()
    private var next = 0
    private var handlers: [Int: () -> Void] = [:]
    private var clients = 0

    private init() {
        guard queue >= 0 else { return }
        _ = fcntl(queue, F_SETFD, FD_CLOEXEC)
        Thread.detachNewThread { [self] in
            var event = kevent()
            while true {
                let n = kevent(queue, nil, 0, &event, 1, nil)
                if n < 0 && errno == EINTR { continue }
                guard n == 1 else { return }
                let handler = lock.withLock { handlers[Int(bitPattern: event.udata)] }
                handler?()
            }
        }
    }

    func register(_ socket: PluginSocket, handler: @escaping () -> Void) throws -> Int {
        try lock.withLock {
            let key = next + 1
            next = key
            try socket.withFD { fd in
                guard listen(fd, 32) == 0 else { throw PluginSocket.Failure.io }
                var change = kevent(ident: UInt(fd), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD),
                                    fflags: 0, data: 0, udata: UnsafeMutableRawPointer(bitPattern: key))
                guard kevent(queue, &change, 1, nil, 0, nil) == 0 else { throw PluginSocket.Failure.io }
            }
            handlers[key] = handler
            return key
        }
    }

    func unregister(_ key: Int) { lock.withLock { handlers[key] = nil } }

    func backOff(_ socket: PluginSocket, registration: Int) {
        guard changeReadEvents(socket, registration: registration, flags: UInt16(EV_DISABLE)) else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) { [self] in
            _ = changeReadEvents(socket, registration: registration, flags: UInt16(EV_ENABLE))
        }
    }

    private func changeReadEvents(_ socket: PluginSocket, registration: Int, flags: UInt16) -> Bool {
        lock.withLock {
            guard handlers[registration] != nil else { return false }
            return (try? socket.withFD { fd in
                var change = kevent(ident: UInt(fd), filter: Int16(EVFILT_READ), flags: flags,
                                    fflags: 0, data: 0, udata: UnsafeMutableRawPointer(bitPattern: registration))
                return kevent(queue, &change, 1, nil, 0, nil) == 0
            }) == true
        }
    }

    func reserveClient() -> Bool {
        lock.withLock {
            guard clients < 256 else { return false }
            clients += 1
            return true
        }
    }

    func releaseClient() { lock.withLock { clients -= 1 } }
}

/// One per-account revocation domain. No blocking I/O, guest RPC or main-actor hop while locked.
/// NetGate invalidation enters this domain synchronously, including off-main host path changes.
final class PluginLoopbackProxy: @unchecked Sendable {
    struct Route: Equatable, Sendable {
        let credential: PluginCredential
        let policy: PluginManifest.HTTP
    }

    struct GuestRoute: Equatable, Sendable {
        let bootID: String
        let instanceID: String
        let generation: UInt64

        var identity: String { bootID + instanceID }
    }

    struct ConnectedFD {
        let fd: Int32
        let release: (Int32) -> Void

        init(_ fd: Int32, release: @escaping (Int32) -> Void = { Darwin.close($0) }) {
            self.fd = fd
            self.release = release
        }

        func discard() {
            if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }
            release(fd)
        }
    }

    typealias Connect = @MainActor (@escaping (ConnectedFD?) -> Void) -> Void

    private final class Listener {
        let socket: PluginSocket
        let route: Route
        var revision = UUID()
        var registration: Int?
        var guest: GuestRoute?
        var sessions: [UUID: Session] = [:]
        var sse = 0

        init(socket: PluginSocket, route: Route) {
            self.socket = socket
            self.route = route
        }
    }

    private final class Session: @unchecked Sendable {
        let id = UUID()
        let client: PluginSocket
        let ticket: String?
        let limited: Bool
        let refusal: PluginHTTP.Unavailable?
        var probe: PluginSocket?
        var upstream: PluginDial?
        var streaming = false

        init(client: PluginSocket, ticket: String?, limited: Bool, refusal: PluginHTTP.Unavailable?) {
            self.client = client
            self.ticket = ticket
            self.limited = limited
            self.refusal = refusal
        }
    }

    private let lock = NSLock()
    #if DEBUG
    @MainActor var connectForTests: Connect?
    #endif
    private let connect: Connect
    private var listeners: [String: Listener] = [:]
    private var network: Int?
    private var guests: [String: GuestRoute] = [:]
    struct Incident: Equatable, Sendable {
        enum Stage: String { case models = "查询模型", messages = "发送消息", other = "转发请求" }
        let time = Date()
        let stage: Stage
        let status = 503
        let reason: PluginHTTP.Unavailable
    }

    private var switching: String?
    private var unavailable: PluginHTTP.Unavailable = .inactive
    private var incidents: [String: Incident] = [:]
    private let changed: @Sendable () -> Void
    private let acceptQueue = PluginAcceptQueue.shared

    init(changed: @escaping @Sendable () -> Void = {}, connect: @escaping Connect) {
        self.connect = connect
        self.changed = changed
    }

    func incident(_ id: String) -> Incident? { lock.withLock { incidents[id] } }

    private func record(_ id: String, stage: Incident.Stage, reason: PluginHTTP.Unavailable) {
        lock.withLock {
            guard listeners[id] != nil else { return }
            incidents[id] = Incident(stage: stage, reason: reason)
        }
        changed()
    }

    /// Revocation changes the revision even if the same endpoint is admitted again.
    func revision(for credential: PluginCredential) -> UUID? {
        lock.withLock {
            guard network != nil, let listener = listeners[credential.pluginID],
                  listener.route.credential == credential, listener.guest != nil else { return nil }
            return listener.revision
        }
    }

    deinit { closeAll() }

    /// Publishing a new network generation revokes all old tickets even if current guests remain.
    func setNetwork(_ generation: Int?) {
        lock.withLock {
            guard generation != network else { return }
            if network != nil { for listener in listeners.values { revoke(listener) } }
            network = generation
        }
    }

    private var hasAdmittedClientsLocked: Bool {
        listeners.values.contains { listener in
            listener.sessions.values.contains { $0.ticket != nil }
        }
    }

    /// A busy proxy vetoes even a delayed retry. Only withdrawGuestsIfIdle can authorize it.
    var hasAdmittedClients: Bool { lock.withLock { hasAdmittedClientsLocked } }

    /// An optional control redial must not cut a live request, including its dial
    /// or SSE response. Withdraw admission under the same lock as accept. The next
    /// plugin sync will publish fresh routes through setGuests as on any disconnect.
    func withdrawGuestsIfIdle() -> Bool {
        lock.withLock {
            guard !hasAdmittedClientsLocked else { return false }
            for listener in listeners.values { listener.revision = UUID(); listener.guest = nil }
            guests.removeAll()
            return true
        }
    }

    func setGuests(_ states: [String: GuestRoute], switching: String? = nil,
                   unavailable: PluginHTTP.Unavailable = .inactive) {
        lock.withLock {
            self.switching = switching
            self.unavailable = unavailable
            for (id, listener) in listeners {
                let next = states[id]
                if let old = listener.guest, old.identity != next?.identity { revoke(listener) }
                listener.guest = next
            }
            guests = states
        }
    }

    /// Called only with the current library and account settings. Errors never move a stable port.
    func updateListeners(_ expected: [String: Route]) -> Set<String> {
        lock.withLock {
            for id in Array(listeners.keys) where listeners[id]?.route != expected[id] { closeListener(id) }
            var unavailable = Set<String>()
            for (id, route) in expected where listeners[id] == nil {
                do {
                    let bound = try PluginSocket.bindLoopback(port: route.credential.hostPort)
                    let listener = Listener(socket: bound.socket, route: route)
                    listener.guest = guests[id]
                    listener.registration = try acceptQueue.register(bound.socket) { [weak self, weak listener] in
                        guard let listener else { return }
                        self?.accept(id, listener: listener)
                    }
                    listeners[id] = listener
                } catch {
                    unavailable.insert(id)
                }
            }
            return unavailable
        }
    }

    func listening(_ id: String) -> Bool { lock.withLock { listeners[id] != nil } }
    func forwarding(_ id: String) -> Bool { lock.withLock { network != nil && listeners[id]?.guest != nil } }
    func close(_ id: String) { lock.withLock { closeListener(id) } }

    func closeAll() {
        lock.withLock { for id in Array(listeners.keys) { closeListener(id) } }
    }

    private func closeListener(_ id: String) {
        guard let listener = listeners.removeValue(forKey: id) else { return }
        incidents[id] = nil
        if let registration = listener.registration { acceptQueue.unregister(registration) }
        listener.socket.close()
        revoke(listener)
    }

    private func revoke(_ listener: Listener) {
        listener.revision = UUID()
        for session in listener.sessions.values { dispose(session) }
        listener.sessions.removeAll()
        listener.sse = 0
    }

    private func dispose(_ session: Session) {
        session.client.close()
        session.upstream?.cancel()
        acceptQueue.releaseClient()
    }

    private func accept(_ id: String, listener: Listener) {
        // Accept and enroll before yielding the domain, including clients which have sent no bytes.
        let session = lock.withLock { () -> Session? in
            guard listeners[id] === listener else { return nil }
            guard let (fd, error) = try? listener.socket.withFD({ fd in
                let accepted = Darwin.accept(fd, nil, nil)
                return (accepted, accepted < 0 ? errno : 0)
            }) else { return nil }
            if (error == EMFILE || error == ENFILE), let registration = listener.registration {
                acceptQueue.backOff(listener.socket, registration: registration)
                return nil
            }
            guard fd >= 0, let socket = try? PluginSocket(fd) else { return nil }
            guard listener.sessions.count < 36, acceptQueue.reserveClient() else { socket.close(); return nil }
            let limited = listener.sessions.count >= 32
            let ticket = network == nil ? nil : listener.guest?.identity
            let reason: PluginHTTP.Unavailable = unavailable == .stopped ? .stopped
                : (network == nil ? .offline : (switching == id ? .switching : unavailable))
            let session = Session(client: socket, ticket: ticket, limited: limited, refusal: ticket == nil ? reason : nil)
            listener.sessions[session.id] = session
            return session
        }
        guard let session else { return }
        let route = listener.route
        Thread.detachNewThread { [weak self] in self?.serve(id, session: session, route: route) }
    }

    private func current(_ id: String, _ session: Session) -> GuestRoute? {
        guard let listener = listeners[id], listener.sessions[session.id] === session,
              network != nil, let guest = listener.guest, guest.identity == session.ticket else { return nil }
        return guest
    }

    private func openUpstream(_ id: String, _ session: Session) throws -> PluginSocket {
        // Reserve the dial before requesting a VZ connection. VZ owns its internal fd until callback.
        let dial = PluginDial()
        guard lock.withLock({
            guard current(id, session) != nil else { return false }
            session.upstream = dial
            return true
        }) else { throw PluginSocket.Failure.closed }

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lock.withLock({ self.current(id, session) != nil && session.upstream === dial }),
                  !dial.isCancelled else { dial.cancel(); return }
            #if DEBUG
            let connect = self.connectForTests ?? self.connect
            #else
            let connect = self.connect
            #endif
            connect { [weak self] descriptor in
                guard let self else { descriptor?.discard(); return }
                self.lock.withLock {
                    guard self.current(id, session) != nil, session.upstream === dial else {
                        descriptor?.discard()
                        dial.cancel()
                        return
                    }
                    let socket = descriptor.flatMap { try? PluginSocket($0.fd, release: $0.release) }
                    dial.complete(socket)
                }
            }
        }
        let socket = try dial.wait(until: deadline)
        guard let guest = lock.withLock({ current(id, session) }) else { throw PluginSocket.Failure.closed }
        let handshake = GuestPluginProtocol.Handshake(bootID: guest.bootID, generation: guest.generation,
                                                       pluginID: id, instanceID: guest.instanceID)
        try socket.write(handshake.line(), by: min(deadline, .now.advanced(by: .seconds(2))))
        let reply = try PluginSocketReader(socket).line(limit: 256, by: deadline, exact: true)
        guard GuestPluginProtocol.Handshake.acceptsReply(Data(reply.dropLast())) else { throw PluginHTTP.Failure.badGateway }
        guard lock.withLock({ current(id, session) != nil }) else { throw PluginSocket.Failure.closed }
        return socket
    }

    private func finishRequest(_ id: String, _ session: Session) {
        lock.withLock {
            session.upstream?.cancel()
            session.upstream = nil
            if session.streaming, let listener = listeners[id], listener.sessions[session.id] === session {
                listener.sse -= 1
                session.streaming = false
            }
        }
    }

    private func reserveSSE(_ id: String, _ session: Session) throws {
        try lock.withLock {
            guard current(id, session) != nil, let listener = listeners[id] else { throw PluginSocket.Failure.closed }
            guard listener.sse < 8 else { throw PluginHTTP.Failure.tooMany }
            listener.sse += 1
            session.streaming = true
        }
    }

    private static func loopbackPort(_ socket: PluginSocket, peer: Bool) throws -> UInt16 {
        try socket.withFD { fd in
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    peer ? getpeername(fd, $0, &length) : getsockname(fd, $0, &length)
                }
            }
            guard result == 0, address.sin_family == AF_INET,
                  address.sin_addr.s_addr == in_addr_t(INADDR_LOOPBACK).bigEndian else {
                throw PluginSocket.Failure.closed
            }
            return UInt16(bigEndian: address.sin_port)
        }
    }

    /// connect can complete before accept. Bind the two live loopback endpoints before
    /// sending any request bytes. Only the in-process probe owns this cancellation handle.
    func bindProbe(_ socket: PluginSocket, credential: PluginCredential, revision: UUID,
                   by deadline: ContinuousClock.Instant) async throws {
        while ContinuousClock.now < deadline {
            let bound = try lock.withLock {
                guard let listener = listeners[credential.pluginID], listener.revision == revision,
                      listener.route.credential == credential, network != nil, listener.guest != nil else {
                    throw PluginConnectionTest.Failure.changed
                }
                let port = try Self.loopbackPort(socket, peer: false)
                guard try Self.loopbackPort(socket, peer: true) == credential.hostPort else {
                    throw PluginSocket.Failure.closed
                }
                guard let session = listener.sessions.values.first(where: {
                    (try? Self.loopbackPort($0.client, peer: true)) == port
                }) else { return false }
                session.probe = socket
                return true
            }
            if bound { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw PluginSocket.Failure.timeout
    }

    func endProbe(_ socket: PluginSocket, pluginID: String) {
        lock.withLock {
            guard let session = listeners[pluginID]?.sessions.values.first(where: { $0.probe === socket }) else { return }
            finishSession(pluginID, session)
        }
    }

    /// Called under lock. Removal wins exactly once against probe cancellation and revocation.
    private func finishSession(_ id: String, _ session: Session) {
        guard let listener = listeners[id], listener.sessions.removeValue(forKey: session.id) != nil else { return }
        dispose(session)
        if session.streaming { listener.sse -= 1 }
    }

    private func serve(_ id: String, session: Session, route: Route) {
        defer { lock.withLock { finishSession(id, session) } }
        let client = session.client
        let reader = PluginSocketReader(client)
        var first = true
        while true {
            var head = false
            var responseStarted = false
            var stage: Incident.Stage = .other
            var upstream503 = false
            do {
                let started = ContinuousClock.now
                let firstByte = try reader.readExactly(1, by: started.advanced(by: .seconds(first ? 10 : 30)))
                let deadline = (first ? started : .now).advanced(by: .seconds(10))
                let lineBytes = try firstByte + reader.httpLine(limit: PluginHTTP.maxHead - 1, by: deadline)
                head = lineBytes.starts(with: "HEAD ".utf8)
                let line = try PluginHTTP.RequestLine(lineBytes)
                if session.limited { throw PluginHTTP.Failure.tooMany }
                let headers = try reader.headers(budget: PluginHTTP.maxHead - lineBytes.count - 2, by: deadline)
                let request = try PluginHTTP.Request(line: line, headers: headers, port: route.credential.hostPort,
                                                     token: route.credential.token, policy: route.policy)
                switch line.target.split(separator: "?").first {
                case "/v1/models": stage = .models
                case "/v1/messages": stage = .messages
                default: break
                }
                if let refusal = session.refusal {
                    record(id, stage: stage, reason: refusal)
                    try client.write(PluginHTTP.Failure.unavailable.wire(head: head, reason: refusal))
                    return
                }
                if request.continueExpected { try client.write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
                let noBody = line.method == "GET" || line.isHead
                if noBody, request.framing == .chunked {
                    try Self.chunks(reader, limit: 0, request: true, idle: .seconds(60), emit: { _ in })
                }
                let upstream: PluginSocket
                do { upstream = try openUpstream(id, session) }
                catch PluginSocket.Failure.timeout { throw PluginHTTP.Failure.timeout }
                catch { throw PluginHTTP.Failure.badGateway }
                do { try upstream.write(request.upstreamHead) }
                catch { throw PluginHTTP.Failure.badGateway }
                try Self.sendRequestBody(request.framing, noBody: noBody, reader: reader, upstream: upstream)

                let upstreamReader = PluginSocketReader(upstream)
                let reply: PluginHTTP.Response
                do {
                    reply = try Self.response(upstreamReader, head: head, request: request, policy: route.policy, upstream503: &upstream503)
                    if reply.requiresEmptyBody { try Self.verifyEmptyBody(reply, reader: upstreamReader) }
                }
                catch PluginSocket.Failure.timeout { throw PluginHTTP.Failure.timeout }
                catch { throw PluginHTTP.Failure.badGateway }
                if reply.status == 503 { record(id, stage: stage, reason: .upstream) }
                if reply.sse { try reserveSSE(id, session) }
                if case .none = reply.body { finishRequest(id, session) }
                responseStarted = true
                try client.write(reply.head)
                if reply.requiresEmptyBody { try client.write(PluginHTTP.endChunks) }
                else { try Self.sendResponseBody(reply, reader: upstreamReader, client: client) }
                finishRequest(id, session)
                if request.close { return }
                first = false
            } catch {
                if !responseStarted, upstream503 {
                    record(id, stage: stage, reason: .unsupportedResponse)
                    try? client.write(PluginHTTP.Failure.badGateway.wire(head: head, reason: .unsupportedResponse))
                } else if !responseStarted, let failure = error as? PluginHTTP.Failure {
                    try? client.write(failure.wire(head: head))
                } else if !responseStarted, case PluginSocket.Failure.malformed = error {
                    try? client.write(PluginHTTP.Failure.badRequest.wire(head: head))
                }
                return
            }
        }
    }

    private static func verifyEmptyBody(_ reply: PluginHTTP.Response, reader: PluginSocketReader) throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        switch reply.body {
        case .untilEOF:
            guard try reader.read(upTo: 1, by: deadline).isEmpty else { throw PluginHTTP.Failure.badGateway }
        case .chunked:
            let size = try PluginHTTP.chunkSize(reader.httpLine(limit: 1024, by: deadline))
            guard size == 0 else { throw PluginHTTP.Failure.badGateway }
            _ = try reader.headers(budget: PluginHTTP.maxHead, by: deadline)
        default: break
        }
    }

    private static func sendRequestBody(_ framing: PluginHTTP.Framing, noBody: Bool, reader: PluginSocketReader,
                                        upstream: PluginSocket) throws {
        func write(_ data: Data) throws {
            do { try upstream.write(data) }
            catch { throw PluginHTTP.Failure.badGateway }
        }
        switch framing {
        case .none: break
        case .length(let n):
            try fixed(reader, count: n, idle: .seconds(60), emit: write)
        case .chunked:
            if !noBody {
                try chunks(reader, limit: PluginHTTP.maxRequest, request: true, idle: .seconds(60)) { try write(PluginHTTP.chunk($0)) }
            }
            try write(PluginHTTP.endChunks)
        }
    }

    private static func response(_ reader: PluginSocketReader, head: Bool, request: PluginHTTP.Request,
                                 policy: PluginManifest.HTTP, upstream503: inout Bool) throws -> PluginHTTP.Response {
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        var remaining = PluginHTTP.maxHead
        while true {
            let line = try reader.httpLine(limit: remaining, by: deadline, exact: true)
            upstream503 = line.starts(with: "HTTP/1.1 503 ".utf8)
            let headers = try reader.headers(budget: remaining - line.count - 2, by: deadline, exact: true)
            let reply = try PluginHTTP.Response(line: line, headers: headers, isHead: head, close: request.close, policy: policy)
            if !reply.interim { return reply }
            remaining -= line.count + 4 + headers.reduce(0) { $0 + $1.name.utf8.count + $1.value.count + 3 }
        }
    }

    private static func sendResponseBody(_ reply: PluginHTTP.Response, reader: PluginSocketReader, client: PluginSocket) throws {
        let idle: Duration = .seconds(reply.sse ? 600 : 60)
        let limit = reply.sse ? Int.max : PluginHTTP.maxResponse
        switch reply.body {
        case .none: break
        case .fixed(let n):
            try fixed(reader, count: n, idle: idle) {
                try client.write(reply.reframeFixed ? PluginHTTP.chunk($0) : $0)
            }
            if reply.reframeFixed { try client.write(PluginHTTP.endChunks) }
        case .chunked:
            try chunks(reader, limit: limit, request: false, idle: idle) { try client.write(PluginHTTP.chunk($0)) }
            try client.write(PluginHTTP.endChunks)
        case .untilEOF:
            var remaining = limit
            while true {
                let bytes = try reader.read(upTo: 16 * 1024, by: .now.advanced(by: idle))
                if bytes.isEmpty { break }
                guard bytes.count <= remaining else { throw PluginSocket.Failure.malformed }
                remaining -= bytes.count
                try client.write(PluginHTTP.chunk(bytes))
            }
            try client.write(PluginHTTP.endChunks)
        }
    }

    private static func fixed(_ reader: PluginSocketReader, count: Int, idle: Duration, emit: (Data) throws -> Void) throws {
        var remaining = count
        while remaining > 0 {
            let bytes = try reader.read(upTo: remaining, by: .now.advanced(by: idle))
            guard !bytes.isEmpty else { throw PluginSocket.Failure.malformed }
            remaining -= bytes.count
            try emit(bytes)
        }
    }

    private static func chunks(_ reader: PluginSocketReader, limit: Int, request: Bool, idle: Duration,
                               emit: (Data) throws -> Void) throws {
        var remaining = limit
        while true {
            let line = try reader.httpLine(limit: 1024, by: .now.advanced(by: idle))
            let size = try PluginHTTP.chunkSize(line)
            if size == 0 {
                let trailers = try reader.headers(budget: PluginHTTP.maxHead, by: .now.advanced(by: idle))
                if request, !trailers.isEmpty { throw PluginHTTP.Failure.badRequest }
                return
            }
            guard size <= remaining else {
                throw request ? (limit == 0 ? PluginHTTP.Failure.badRequest : .tooLarge) : PluginHTTP.Failure.badGateway
            }
            remaining -= size
            try fixed(reader, count: size, idle: idle, emit: emit)
            guard try reader.readExactly(2, by: .now.advanced(by: idle)) == Data([13, 10]) else {
                throw PluginSocket.Failure.malformed
            }
        }
    }
}

/// A cancellable slot before the VZ completion delivers a socket. It also wakes the worker if a
/// connection is revoked before the callback arrives. No worker waits for the VZ queue on close.
private final class PluginDial: @unchecked Sendable {
    private let condition = NSCondition()
    private var socket: PluginSocket?
    private var cancelled = false
    private var completed = false

    var isCancelled: Bool { condition.withLock { cancelled } }

    func complete(_ socket: PluginSocket?) {
        condition.withLock {
            if cancelled { socket?.close(); return }
            self.socket = socket
            completed = true
            condition.broadcast()
        }
    }

    func cancel() {
        condition.withLock {
            cancelled = true
            socket?.close()
            socket = nil
            condition.broadcast()
        }
    }

    func wait(until deadline: ContinuousClock.Instant) throws -> PluginSocket {
        let timer = DispatchSource.makeTimerSource()
        let remaining = ContinuousClock.now.duration(to: deadline).components
        timer.schedule(deadline: .now() + Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.condition.withLock {
                if !self.completed {
                    self.cancelled = true
                    self.condition.broadcast()
                }
            }
        }
        timer.activate()
        defer { timer.cancel() }
        return try condition.withLock {
            while !completed && !cancelled { condition.wait() }
            guard ContinuousClock.now < deadline else { throw PluginSocket.Failure.timeout }
            guard let socket, !cancelled else { throw PluginSocket.Failure.closed }
            return socket
        }
    }
}

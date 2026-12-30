import CCHCore
import Darwin
import Foundation
import Virtualization

enum VsockPort {
    static let control: UInt32 = 1024
    static let pty: UInt32 = 1025
    static let ssh: UInt32 = 1026
    static let plugin: UInt32 = 1028
}

/// Opens vsock connections to `cch-guestd`. Must be used on the VM's queue (main).
@MainActor
enum Vsock {
    static func connect(_ vm: VZVirtualMachine, port: UInt32, completion: @escaping (Result<VZVirtioSocketConnection, Error>) -> Void) {
        guard let dev = vm.socketDevices.first as? VZVirtioSocketDevice else {
            completion(.failure(NSError(domain: "cchouse", code: 1, userInfo: [NSLocalizedDescriptionKey: "环境通信通道未就绪"])))
            return
        }
        dev.connect(toPort: port) { completion($0) }
    }

    /// Retries until the guest daemon listens (boot) or `attempts` run out.
    static func connectRetrying(_ vm: VZVirtualMachine, port: UInt32, attempts: Int = 120, delay: TimeInterval = 0.5,
                                completion: @escaping (Result<VZVirtioSocketConnection, Error>) -> Void) {
        connect(vm, port: port) { r in
            switch r {
            case .success: completion(r)
            case .failure where attempts > 1 && vm.state == .running:
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    connectRetrying(vm, port: port, attempts: attempts - 1, delay: delay, completion: completion)
                }
            case .failure: completion(r)
            }
        }
    }
}

/// Full-duplex byte copy between two fds on dedicated threads; half-closes on EOF, calls `done` once.
final class FDBridge {
    private let a: Int32, b: Int32
    private let keepAlive: [AnyObject]
    private let response: Data
    private let guestPrefix: Data
    private let filterPTY: Bool
    private let lock = NSLock()
    private var finished = 0
    private let done: () -> Void

    init(_ a: Int32, _ b: Int32, keepAlive: [AnyObject] = [], response: Data = Data(),
         guestPrefix: Data = Data(), filterPTY: Bool = false, done: @escaping () -> Void) {
        self.a = a; self.b = b; self.keepAlive = keepAlive; self.done = done
        self.response = response
        self.guestPrefix = guestPrefix
        self.filterPTY = filterPTY
        var one: Int32 = 1
        for fd in [a, b] {
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        }
    }

    func start() {
        Thread.detachNewThread { [self] in pump(from: a, to: b) }
        Thread.detachNewThread { [self] in pump(from: b, to: a) }
    }

    var isLive: Bool { lock.withLock { finished == 0 } }

    func cancel() {
        lock.withLock {
            if finished < 2 { shutdown(a, SHUT_RDWR); shutdown(b, SHUT_RDWR) }
        }
    }

    private func pump(from src: Int32, to dst: Int32) {
        defer { finishedPump(to: dst) }
        let output = src == b
        var frames = PTYFrameDecoder()
        var filter = TerminalEscapeFilter()
        func forward(_ data: Data) -> Bool {
            guard output && filterPTY else { return Self.writeAll(data, to: dst) }
            guard let decoded = try? frames.feed(data) else { cancel(); return false }
            for var frame in decoded {
                if frame.kind == .data {
                    frame.payload = filter.feed(frame.payload)
                    if frame.payload.isEmpty { continue }
                }
                if !Self.writeAll(frame.encoded(), to: dst) { return false }
            }
            return true
        }
        if output {
            guard Self.writeAll(response, to: dst), forward(guestPrefix) else { return }
        }
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(src, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            guard forward(Data(buf.prefix(n))) else { break }
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var off = 0
            while off < bytes.count {
                let w = write(fd, bytes.baseAddress! + off, bytes.count - off)
                if w < 0 && errno == EINTR { continue }
                if w <= 0 { return false }
                off += w
            }
            return true
        }
    }

    private func finishedPump(to dst: Int32) {
        shutdown(dst, SHUT_WR)
        lock.lock(); finished += 1; let all = finished == 2; lock.unlock()
        if all { done() }
        else {
            // The other direction may be blocked on a peer that never closes; force it after a grace period.
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in
                // Under the lock: once finished hits 2, `done` may close both fds and the numbers
                // can be reused, so a late shutdown must never run outside this check.
                lock.lock(); defer { lock.unlock() }
                if finished < 2 { shutdown(a, SHUT_RDWR); shutdown(b, SHUT_RDWR) }
            }
        }
    }
}

/// vsock 1024 NDJSON control client with request/response correlation and event fan-out.
@MainActor
final class GuestChannel {
    typealias Body = [String: SendableJSON]

    private var connection: VZVirtioSocketConnection?
    /// The live connection's reader, writer and close. Each connection gets its own writer (own
    /// serial queue + generation); `FDConnection` cancels the reader and drains the writer before it
    /// closes the connection — on `dropConnection()`, or on deinit if the channel goes away live.
    private var io: FDConnection?
    private var writer: SerialFDWriter?
    private var generation = 0
    /// Rises with every adopted connection: a caller can tell a reply belongs to the connection it asked on.
    var connectionGeneration: Int { generation }
    private var splitter = LineSplitter()
    private var nextID = 1
    private var pending: [String: (Result<Body, Error>) -> Void] = [:]
    private var managementQueue: [DesktopDelivery] = []
    private var managementResponses: [String: (Data, Bool) -> Void] = [:]
    private var desktopResponses: [String: DesktopGuest.Request] = [:]
    private weak var vm: VZVirtualMachine?
    private var attachment = UUID()
    private var closed = false
    private(set) var interactionsAllowed = true

    var onEvent: ((GuestProtocol.Event) -> Void)?
    var onDesktopEvent: ((DesktopGuest.Event) -> Void)?
    var onConnected: (() -> Void)?
    /// A live connection went away (guestd EOF, reconnect, close): whatever it reported is stale now.
    var onDisconnected: (() -> Void)?
    private(set) var isConnected = false

    init(writer: SerialFDWriter? = nil) {
        if let writer { adopt(writer: writer) }
    }

    func adopt(writer: SerialFDWriter) {
        precondition(!isConnected)
        self.writer = writer
        generation = writer.generation
        isConnected = true
    }

    typealias GuestError = GuestChannelError

    enum DesktopRequestFailure: Error, Equatable {
        case notSent
        case rejected(DesktopGuest.Code)
    }

    /// Once the serial writer has admitted the frame, a missing response is ambiguous.
    /// A timeout can still cancel a queued frame, before reporting it as not sent.
    private final class DesktopDelivery: @unchecked Sendable {
        private enum State { case queued, committed, cancelled }
        private let lock = NSLock()
        private var state = State.queued

        func commit() -> Bool {
            lock.withLock {
                guard state == .queued else { return false }
                state = .committed
                return true
            }
        }

        func cancelBeforeCommit() -> Bool {
            lock.withLock {
                guard state == .queued else { return false }
                state = .cancelled
                return true
            }
        }
    }

    /// Starts (re)connecting; called on main once the VM is running.
    func attach(to vm: VZVirtualMachine) {
        self.vm = vm
        attachment = UUID()
        closed = false
        dial(for: attachment)
    }

    private func dial(for attachment: UUID) {
        guard !closed, self.attachment == attachment, let vm else { return }
        Vsock.connectRetrying(vm, port: VsockPort.control) { [weak self] r in
            guard let self, !self.closed, self.attachment == attachment, self.vm === vm else {
                if case .success(let stale) = r { stale.close() }
                return
            }
            switch r {
            case .success(let conn): self.adopt(conn)
            case .failure:
                if vm.state == .running {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.dial(for: attachment) }
                }
            }
        }
    }

    private func adopt(_ conn: VZVirtioSocketConnection) {
        dropConnection() // never two live connections
        connection = conn
        splitter = LineSplitter()
        let fd = conn.fileDescriptor
        let attachment = self.attachment
        let w = SerialFDWriter(fd: fd, generation: generation + 1, label: "cchouse.guest.write")
        adopt(writer: w)
        // The read source cancels itself on EOF (M0 learning: no EOF event flood while main is busy,
        // e.g. inside NSApp.terminate); dropConnection waits for it to unregister before the close.
        let reader = FDReadSource(fd: fd, label: "cchouse.guest.read.\(generation)", onData: { [weak self] data in
            DispatchQueue.main.async {
                guard let self, self.attachment == attachment, self.connection === conn else { return }
                for line in self.splitter.feed(data) { self.handle(line) }
            }
        }, onEnd: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.attachment == attachment, self.connection === conn else { return }
                self.dropConnection()
                if !self.closed { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.dial(for: attachment) } }
            }
        })
        io = FDConnection(reader: reader, writer: w, release: { conn.close() })
        onConnected?()
    }

    /// One NDJSON line from guestd (internal so tests can play guestd's replies).
    func handle(_ line: Data) {
        switch GuestProtocol.decode(line: line) {
        case .response(let id, let ok, let body)?:
            if let receive = managementResponses[id] {
                pending.removeValue(forKey: id)
                receive(line, ok)
                return
            }
            if let request = desktopResponses[id] {
                guard GuestProtocol.desktopLineIsStrict(line) else { return }
                if !ok {
                    guard let code = try? request.failure(body) else { return }
                    pending.removeValue(forKey: id)?(.failure(code))
                    return
                }
            }
            guard let cb = pending.removeValue(forKey: id) else { return }
            cb(ok ? .success(body) : .failure(GuestError(kind: .remote,
                                                         message: body["error"]?.string ?? "guest error",
                                                         code: body["code"]?.string)))
        case .event(let e)?:
            onEvent?(e)
        case .desktopEvent(let event)?:
            onDesktopEvent?(event)
        case nil:
            break
        }
    }

    /// Order matters: stop reading and wait for the read source to unregister, cancel + drain this
    /// connection's writes, then release the fd.
    /// After this returns nothing queued for the old connection can reach a reused fd number.
    func dropConnection() {
        let hadConnection = connection != nil || writer != nil
        io?.tearDown() // reader → writer → conn.close(), once
        io = nil
        writer?.cancelAndDrain() // no-op after io; still stops a writer injected by tests
        writer = nil
        connection = nil
        isConnected = false
        let waiting = pending
        pending.removeAll()
        for cb in waiting.values { cb(.failure(GuestError(kind: .disconnected, message: "环境连接已断开"))) }
        if hadConnection { onDisconnected?() }
    }

    func close() {
        closed = true
        attachment = UUID()
        vm = nil
        dropConnection()
    }

    var hasPendingRequests: Bool { !pending.isEmpty }

    /// Drop any unacknowledged desktop policy with its connection. A new peer starts
    /// closed and must complete its own handshake before application requests resume.
    @discardableResult
    func reconnect(ifAdmitted admit: () -> Bool = { true }) -> Bool {
        guard !closed, isConnected, admit() else { return false }
        attachment = UUID()
        dropConnection()
        dial(for: attachment)
        return true
    }

    func setInteractionsAllowed(_ allowed: Bool) {
        if !allowed { writer?.cancelQueuedInteractions() }
        interactionsAllowed = allowed
    }

    func afterPendingWrites(_ completion: @escaping @MainActor () -> Void) {
        guard let writer else { completion(); return }
        writer.afterPendingWrites { DispatchQueue.main.async { completion() } }
    }

    /// Thread-safe handle binding an async Task's cancellation callback to a pending request ID.
    final class PendingRequestBox: @unchecked Sendable {
        private let lock = NSLock()
        private var id: String?
        private var cancelled = false

        var isCancelled: Bool { lock.withLock { cancelled } }

        func attach(_ id: String) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                self.id = id
                return true
            }
        }

        func cancel() -> String? {
            lock.withLock {
                cancelled = true
                let current = id
                id = nil
                return current
            }
        }
    }

    func cancelPending(_ id: String) {
        desktopResponses.removeValue(forKey: id)
        pending.removeValue(forKey: id)?(.failure(CancellationError()))
    }

    /// Sends a request; completion on main. Fails fast when not connected or over limits.
    @discardableResult
    func send(_ req: GuestProtocol.Request, timeout: TimeInterval = 10, completion: ((Result<Body, Error>) -> Void)? = nil) -> String? {
        send(req, timeout: timeout, admit: nil, completion: completion)
    }

    @discardableResult
    func send(_ req: GuestProtocol.Request, timeout: TimeInterval, admit: (@Sendable () -> Bool)?,
              completion: ((Result<Body, Error>) -> Void)? = nil) -> String? {
        let cb = completion ?? { _ in }
        if let problem = req.validate() { cb(.failure(GuestError(kind: .validationFailed, message: problem))); return nil }
        let interaction: Bool
        switch req {
        case .desktop(let request): interaction = request.interaction
        case .pluginConsole, .clipboardSet, .pasteText, .openURL, .scroll, .imePreedit, .imeCommit, .imeReset,
             .clipboardImageBegin, .clipboardImageChunk, .clipboardImageCommit:
            interaction = true
        case .ping, .dropCaches, .shareFenceBegin, .shareFenceCommit, .syncBinds, .clipboardImageClear,
             .claudeStatus, .syncTime, .syncGeo, .displayScale, .colorScheme,
             .chromiumPreparePoweroff, .chromiumPause, .chromiumResume, .pluginSync, .pluginTrial:
            interaction = false
        }
        guard !interaction || interactionsAllowed else {
            cb(.failure(GuestError(kind: .interactionsPaused, message: "环境操作期间暂停发送输入")))
            return nil
        }
        guard let w = writer, !w.isCancelled else { cb(.failure(GuestError(kind: .notReady, message: "环境尚未就绪"))); return nil }
        let id = String(nextID); nextID += 1
        guard let line = try? req.line(id: id) else { cb(.failure(GuestError(kind: .encodeFailed, message: "encode"))); return nil }
        // Last line of defense: never hand guestd a line it would drop (vsock 1024 NDJSON limit).
        guard line.count <= GuestProtocol.maxLine else { cb(.failure(GuestError(kind: .payloadTooLarge, message: "请求编码后过大，未发送"))); return nil }
        if case .desktop(let request) = req {
            desktopResponses[id] = request
            pending[id] = { [weak self] result in
                self?.desktopResponses.removeValue(forKey: id)
                cb(result)
            }
        } else {
            pending[id] = cb
        }
        enqueue(line, id: id, writer: w, interaction: interaction, timeout: timeout, admit: admit)
        return id
    }

    private func enqueue(_ line: Data, id: String, writer w: SerialFDWriter, interaction: Bool,
                         timeout: TimeInterval, admit: (@Sendable () -> Bool)?) {
        let gen = w.generation
        w.write(line, interaction: interaction, admit: admit) { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == gen else { return }
                self.pending.removeValue(forKey: id)?(.failure(GuestError(kind: .writeFailed, message: "写入失败")))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.pending.removeValue(forKey: id)?(.failure(GuestError(kind: .timedOut, message: "环境响应超时")))
        }
    }

    func providers(_ request: GuestPluginProtocol.Management, timeout: TimeInterval? = nil,
                   admit: @escaping @Sendable () -> Bool) async throws -> GuestPluginProtocol.Management.Directory {
        try await manage(timeout: timeout ?? request.timeout, admit: admit, line: request.line) { bytes, id, _ in
            try GuestPluginProtocol.Management.decode(bytes, id: id)
        }
    }

    func openPluginConsole(_ instance: String, timeout: TimeInterval = 10,
                           admit: @escaping @Sendable () -> Bool) async throws {
        let request = GuestProtocol.Request.pluginConsole(instance)
        try await manage(timeout: timeout, admit: admit, line: request.line) { _, _, ok in
            guard ok else { throw GuestPluginProtocol.Management.Failure.unavailable }
        }
    }

    private func manage<Reply: Sendable>(timeout: TimeInterval, admit: @escaping @Sendable () -> Bool,
                                         line: (String) throws -> Data,
                                         decode: @escaping (Data, String, Bool) throws -> Reply) async throws -> Reply {
        typealias Manage = GuestPluginProtocol.Management
        // The plugin accepts one request at a time. Drain committed requests even if
        // the view left, and only start the next deadline once that request is sent.
        let original = generation
        let delivery = DesktopDelivery()
        managementQueue.append(delivery)
        defer { managementQueue.removeAll { $0 === delivery } }
        while managementQueue.first !== delivery {
            try await Task.sleep(for: .milliseconds(50))
            guard generation == original, interactionsAllowed, admit() else { throw Manage.Failure.unavailable }
        }
        try Task.checkCancellation()
        guard let writer, !writer.isCancelled, interactionsAllowed, admit() else { throw Manage.Failure.unavailable }
        let id = String(nextID)
        nextID += 1
        let frame = try line(id)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                pending[id] = { [weak self] _ in
                    _ = delivery.cancelBeforeCommit()
                    self?.managementResponses.removeValue(forKey: id)
                    continuation.resume(throwing: Manage.Failure.unavailable)
                }
                managementResponses[id] = { [weak self] bytes, ok in
                    self?.managementResponses.removeValue(forKey: id)
                    guard !delivery.cancelBeforeCommit(), admit() else { continuation.resume(throwing: Manage.Failure.unavailable); return }
                    continuation.resume(with: Result { try decode(bytes, id, ok) })
                }
                enqueue(frame, id: id, writer: writer, interaction: true, timeout: timeout,
                        admit: { admit() && delivery.commit() })
            }
        } onCancel: {
            if delivery.cancelBeforeCommit() {
                Task { @MainActor [weak self] in self?.cancelPending(id) }
            }
        }
    }

    func sendAsync(_ req: GuestProtocol.Request, timeout: TimeInterval = 15) async throws -> Body {
        try Task.checkCancellation()
        let box = PendingRequestBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let id = send(req, timeout: timeout) { result in
                    continuation.resume(with: result)
                }
                if let id, !box.attach(id) {
                    cancelPending(id)
                }
            }
        } onCancel: {
            if let id = box.cancel() {
                Task { @MainActor [weak self] in self?.cancelPending(id) }
            }
        }
    }

    /// onReply runs after validation, before handle processes the next line from the same read.
    func desktop(_ request: DesktopGuest.Request, timeout: TimeInterval = 10,
                 admit: (@Sendable () -> Bool)? = nil,
                 onReply: (@MainActor (DesktopGuest.Reply) throws -> Void)? = nil) async throws -> DesktopGuest.Reply {
        try Task.checkCancellation()
        let delivery = DesktopDelivery()
        let box = PendingRequestBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    _ = delivery.cancelBeforeCommit()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let id = send(.desktop(request), timeout: timeout, admit: {
                    admit?() != false && delivery.commit()
                }) { result in
                    switch result {
                    case .success(let body):
                        continuation.resume(with: Result {
                            let reply = try request.reply(body)
                            try onReply?(reply)
                            return reply
                        })
                    case .failure(let code as DesktopGuest.Code):
                        continuation.resume(throwing: DesktopRequestFailure.rejected(code))
                    case .failure(let error as CancellationError):
                        _ = delivery.cancelBeforeCommit()
                        continuation.resume(throwing: error)
                    case .failure(let error):
                        if box.isCancelled {
                            _ = delivery.cancelBeforeCommit()
                            continuation.resume(throwing: CancellationError())
                        } else if delivery.cancelBeforeCommit() {
                            continuation.resume(throwing: DesktopRequestFailure.notSent)
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                if let id, !box.attach(id) {
                    _ = delivery.cancelBeforeCommit()
                    cancelPending(id)
                }
            }
        } onCancel: {
            _ = delivery.cancelBeforeCommit()
            if let id = box.cancel() {
                Task { @MainActor [weak self] in self?.cancelPending(id) }
            }
        }
    }
}

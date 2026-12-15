import CCHCore
import Darwin
import Foundation

/// One poll loop owns all socket writes. A partially written frame finishes first, but waiting
/// for input credit never blocks a signal or a terminal resize.
public final class AttachSession {
    public struct Limits: Sendable {
        let outputBytes: Int
        let noProgress: TimeInterval
        let errorFlush: TimeInterval
        let signalGrace: TimeInterval

        public init(outputBytes: Int = 1 << 20, noProgress: TimeInterval = 15,
                    errorFlush: TimeInterval = 1, signalGrace: TimeInterval = 10) {
            self.outputBytes = outputBytes
            self.noProgress = noProgress
            self.errorFlush = errorFlush
            self.signalGrace = signalGrace
        }
    }

    private struct Failure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private struct Output {
        var bytes = Data()
        var offset = 0
        var progressed = UInt64(0)
        var count: Int { bytes.count - offset }

        mutating func append(_ data: Data, now: UInt64) {
            guard !data.isEmpty else { return }
            if count == 0 { progressed = now }
            if offset >= 64 * 1024 {
                bytes.removeSubrange(..<offset)
                offset = 0
            }
            bytes.append(data)
        }

        mutating func write(to fd: Int32, progress: (Data) -> Void) throws {
            let start = offset
            let length = min(count, 64 * 1024)
            let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + start, length) }
            if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
            guard n > 0 else { throw Failure("本地输出写入失败") }
            progress(bytes.subdata(in: start..<(start + n)))
            offset += n
            progressed = DispatchTime.now().uptimeNanoseconds
            if count == 0 { bytes.removeAll(keepingCapacity: true); offset = 0 }
        }
    }

    private struct Outgoing {
        let bytes: Data
        let isInput: Bool
        let creditCost: Int
        let deadline: UInt64?
        var offset = 0

        init(_ frame: PTYFrame, isInput: Bool = false, deadline: UInt64? = nil) {
            self.bytes = frame.encoded()
            self.isInput = isInput
            self.creditCost = frame.kind == .data ? frame.payload.count : 0
            self.deadline = deadline
        }
    }

    private enum TerminalFrame {
        case exit(Int32), error(String, deadline: UInt64)
    }

    private let socket: Int32
    private let input: Int32
    private let output: Int32
    private let errorOutput: Int32
    private let tty: Bool
    private let stdin: AttachStdin?
    private let limits: Limits
    private let rawTTY: RawTTY
    internal let signals = SessionSignals()
    internal private(set) var pollIterations = 0
    private var decoder = PTYFrameDecoder()
    private var filter = TerminalEscapeFilter()
    private var received: PTYFrame?
    private var stdoutQueue = Output(), stderrQueue = Output()
    private var terminal: TerminalFrame?
    private var blockedSince: UInt64?
    private var credit = 0
    private var inputBytes = Data()
    private var unscannedInput = Data()
    private var ctrlVScanner = CtrlVScanner()
    private var escapeDeadline: UInt64?
    private var heldPasteKey: Data?
    private let pasteHandler: (@Sendable () -> ClipboardPasteResult)?
    private var pasteWake: PasteWakePipe?
    private var inputEnded = false
    private var eofQueued = false
    private var outgoing: Outgoing?
    private var deferredInput: Outgoing?
    private var controls: [Outgoing] = []
    private var resize: Outgoing?
    private var firstSignals: Set<Int32> = []
    private var terminationDeadline: UInt64?
    private var windowSize: (Int, Int)
    private let filterOutput: Bool

    public init(socket: Int32, tty: Bool, stdin: AttachStdin?, input: Int32 = STDIN_FILENO,
                output: Int32 = STDOUT_FILENO, errorOutput: Int32 = STDERR_FILENO, limits: Limits = Limits(),
                pasteHandler: (@Sendable () -> ClipboardPasteResult)? = nil) {
        self.socket = socket
        self.tty = tty
        self.stdin = stdin
        self.input = input
        self.output = output
        self.errorOutput = errorOutput
        self.limits = limits
        self.pasteHandler = tty ? pasteHandler : nil
        self.rawTTY = RawTTY(input: input, output: output)
        self.windowSize = RawTTY.size()
        self.filterOutput = tty && isatty(output) == 1
    }

    public func run() -> Int32 {
        var diagnostic: String?
        var local: NonBlockingFDs?
        let watches = signals.watch(resize: tty)
        defer {
            shutdown(socket, SHUT_RDWR)
            local?.restore()
            rawTTY.restore()
            if let diagnostic { CLIOutput.diagnostic(diagnostic, to: errorOutput) }
            watches.forEach { $0.stop() }
            signals.close()
        }
        if tty { rawTTY.enable() }
        do {
            if pasteHandler != nil {
                guard let pipe = PasteWakePipe() else { throw Failure("无法准备图片粘贴") }
                pasteWake = pipe
            }
            local = try NonBlockingFDs([output, errorOutput] + (tty || stdin == .pipe ? [input] : []))
            return try transfer(diagnostic: &diagnostic)
        } catch let failure as Failure {
            diagnostic = failure.message
            return 125
        } catch {
            diagnostic = "会话协议或本地 I/O 出错"
            return 125
        }
    }

    private func transfer(diagnostic: inout String?) throws -> Int32 {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            try consumeSignals(now: now)
            try consumeFrames(now: now)
            if let escapeDeadline, now >= escapeDeadline {
                ctrlVScanner.flushEscape(forwarding: &inputBytes)
                self.escapeDeadline = nil
            }
            let queued = stdoutQueue.count + stderrQueue.count
            let blocked = queued >= limits.outputBytes || received != nil
            blockedSince = blocked ? blockedSince ?? now : nil

            switch terminal {
            case .exit(let code):
                if queued == 0 { return code }
                for stream in [stdoutQueue, stderrQueue] where stream.count > 0 {
                    guard now < stream.progressed + nanos(limits.noProgress) else { throw Failure("终端尾部输出未能写完") }
                }
            case .error(let message, let deadline):
                diagnostic = message
                if queued == 0 || now >= deadline { return 125 }
            case nil:
                if let blockedSince {
                    let progress = max(blockedSince, stdoutQueue.progressed, stderrQueue.progressed)
                    guard now < progress + nanos(limits.noProgress) else { throw Failure("本地输出长时间无进展，会话已中止") }
                }
                try prepareOutgoing(now: now)
            }

            let socketEvents = (terminal == nil && !blocked ? POLLIN : 0) | (terminal == nil && outgoing != nil ? POLLOUT : 0)
            let readInput = terminal == nil && (tty || stdin == .pipe) && !inputEnded && inputBytes.isEmpty && heldPasteKey == nil
            var fds = [
                pollfd(fd: socketEvents == 0 ? -1 : socket, events: Int16(socketEvents), revents: 0),
                pollfd(fd: readInput ? input : -1, events: Int16(POLLIN), revents: 0),
                pollfd(fd: stdoutQueue.count == 0 ? -1 : output, events: Int16(POLLOUT), revents: 0),
                pollfd(fd: stderrQueue.count == 0 ? -1 : errorOutput, events: Int16(POLLOUT), revents: 0),
                pollfd(fd: terminal == nil && heldPasteKey != nil ? pasteWake?.readFD ?? -1 : -1,
                       events: Int16(POLLIN), revents: 0),
                pollfd(fd: signals.wakeFD, events: Int16(POLLIN), revents: 0),
            ]
            let timeout = pollTimeout(now: now)
            let count = nfds_t(fds.count)
            pollIterations += 1
            let rc = poll(&fds, count, timeout)
            if rc < 0 && errno == EINTR { continue }
            guard rc >= 0 else { throw Failure("无法等待会话 I/O") }
            if fds[2].revents != 0 { try stdoutQueue.write(to: output, progress: rawTTY.track) }
            if fds[3].revents != 0 { try stderrQueue.write(to: errorOutput) { _ in } }
            if fds[1].revents != 0 { try readStdin() }
            if fds[4].revents != 0 { finishPaste(now: DispatchTime.now().uptimeNanoseconds) }
            if fds[0].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL) != 0, socketEvents & POLLIN != 0 {
                try readSocket()
                // An EXIT coalesced with the peer's close takes precedence over a simultaneous
                // failure writing further stdin to that peer.
                try consumeFrames(now: DispatchTime.now().uptimeNanoseconds)
            }
            if terminal == nil && fds[0].revents & Int16(POLLOUT | POLLHUP | POLLERR | POLLNVAL) != 0 {
                try writeSocket()
            }
        }
    }

    private func consumeFrames(now: UInt64) throws {
        while terminal == nil {
            if received == nil, var next = try decoder.nextFrame(maxPayload: 64 * 1024) {
                if next.kind == .data && filterOutput { next.payload = filter.feed(next.payload) }
                received = next
            }
            guard let frame = received else { return }
            switch frame.kind {
            case .data, .stderr:
                guard frame.payload.count <= limits.outputBytes else { throw FrameError.invalidPayload }
                guard frame.payload.count <= limits.outputBytes - stdoutQueue.count - stderrQueue.count else { return }
                if frame.kind == .data {
                    stdoutQueue.append(frame.payload, now: now)
                } else {
                    stderrQueue.append(frame.payload, now: now)
                }
            case .window:
                let window = try frame.decode(PTYFrame.Window.self)
                guard window.bytes > 0, window.bytes <= UInt64(PTYFrame.maxInputCredit - credit) else {
                    throw FrameError.invalidPayload
                }
                credit += Int(window.bytes)
            case .exit:
                guard let code = frame.exitCode, (0...255).contains(code),
                      decoder.takeBufferedBytes().isEmpty else { throw FrameError.invalidPayload }
                terminal = .exit(Int32(code))
            case .error:
                let payload = try? frame.decode(PTYFrame.ErrorPayload.self)
                terminal = .error(payload?.message ?? "账号环境会话出错", deadline: now + nanos(limits.errorFlush))
            default: throw FrameError.invalidPayload
            }
            received = nil
        }
    }

    private func consumeSignals(now: UInt64) throws {
        let events = signals.take()
        for (number, count) in events {
            if number == SIGWINCH {
                let current = RawTTY.size()
                if windowSize != (current.cols, current.rows) {
                    windowSize = (current.cols, current.rows)
                    resize = Outgoing(.resize(cols: min(current.cols, 1000), rows: min(current.rows, 1000)))
                }
                continue
            }
            guard count == 1, firstSignals.insert(number).inserted else { throw Failure("已中止账号会话") }
            if let value = SessionSignals.names[number], terminal == nil {
                controls.append(Outgoing(value.frame(), deadline: now + nanos(1)))
            }
            if number == SIGTERM || number == SIGHUP {
                terminationDeadline = min(terminationDeadline ?? .max, now + nanos(limits.signalGrace))
            }
        }
        if let deadline = terminationDeadline, now >= deadline { throw Failure("账号会话未在信号宽限期内退出") }
    }

    private func prepareOutgoing(now: UInt64) throws {
        for frame in controls + [outgoing].compactMap({ $0 }) {
            if let deadline = frame.deadline, now >= deadline { throw Failure("信号未能写入账号会话") }
        }
        if let writing = outgoing, writing.isInput, writing.offset == 0, !controls.isEmpty || resize != nil {
            deferredInput = writing
            outgoing = nil
        }
        guard outgoing == nil else { return }
        if !controls.isEmpty {
            outgoing = controls.removeFirst()
        } else if let resize {
            outgoing = resize
            self.resize = nil
        } else if let deferredInput {
            outgoing = deferredInput
            self.deferredInput = nil
        } else if credit > 0 && !inputBytes.isEmpty {
            let count = min(credit, inputBytes.count, PTYFrame.maxInputFrame)
            outgoing = Outgoing(.data(Data(inputBytes.prefix(count))), isInput: true)
            inputBytes.removeFirst(count)
        } else if !tty && stdin == .pipe && inputEnded && !eofQueued && inputBytes.isEmpty {
            eofQueued = true
            outgoing = Outgoing(PTYFrame(.stdinEOF, Data()), isInput: true)
        }
    }

    private func writeSocket() throws {
        guard var frame = outgoing else { return }
        let offset = frame.offset
        let n = frame.bytes.withUnsafeBytes {
            send(socket, $0.baseAddress! + offset, $0.count - offset, MSG_DONTWAIT)
        }
        if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard n > 0 else { throw Failure("无法写入账号会话") }
        frame.offset += n
        if frame.offset == frame.bytes.count {
            credit -= frame.creditCost
            outgoing = nil
        } else {
            outgoing = frame
        }
    }

    private func readSocket() throws {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let n = recv(socket, &buffer, buffer.count, MSG_DONTWAIT)
        if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard n > 0 else { throw Failure("账号会话在返回退出状态前已断开") }
        decoder.append(Data(buffer.prefix(n)))
    }

    private func readStdin() throws {
        var buffer = [UInt8](repeating: 0, count: PTYFrame.maxInputFrame)
        let n = read(input, &buffer, buffer.count)
        if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
        if n < 0 && !(tty && errno == EIO) { throw Failure("读取本地输入失败") }
        if n <= 0 {
            inputEnded = true
            ctrlVScanner.flushEscape(forwarding: &inputBytes)
            escapeDeadline = nil
        } else if pasteHandler != nil {
            unscannedInput.append(contentsOf: buffer.prefix(n))
            scanInput(now: DispatchTime.now().uptimeNanoseconds)
        } else {
            inputBytes = Data(buffer.prefix(n))
        }
    }

    private func scanInput(now: UInt64) {
        guard let pasteHandler, let pasteWake else { return }
        heldPasteKey = ctrlVScanner.scan(&unscannedInput, forwarding: &inputBytes)
        if heldPasteKey != nil { pasteWake.perform(pasteHandler) }
        escapeDeadline = ctrlVScanner.hasPartialEscape ? now + 25_000_000 : nil
    }

    private func finishPaste(now: UInt64) {
        guard let key = heldPasteKey, let result = pasteWake?.take() else { return }
        switch result {
        case .ready(let notice):
            if let notice, isatty(errorOutput) == 1 {
                stderrQueue.append(CLIOutput.diagnosticData(notice), now: now)
            }
            inputBytes.append(key)
        case .passthrough:
            inputBytes.append(key)
        case .cancelled(let notice):
            if let notice, isatty(errorOutput) == 1 {
                stderrQueue.append(CLIOutput.diagnosticData(notice), now: now)
            }
        }
        scanInput(now: now)
    }

    private func pollTimeout(now: UInt64) -> Int32 {
        var next: UInt64?
        func consider(_ deadline: UInt64?) {
            guard let deadline else { return }
            next = next.map { min($0, deadline) } ?? deadline
        }
        consider(escapeDeadline)
        consider(terminationDeadline)
        switch terminal {
        case .exit:
            if stdoutQueue.count > 0 { consider(stdoutQueue.progressed &+ nanos(limits.noProgress)) }
            if stderrQueue.count > 0 { consider(stderrQueue.progressed &+ nanos(limits.noProgress)) }
        case .error(_, let deadline):
            consider(deadline)
        case nil:
            if let blockedSince {
                let progress = max(blockedSince, stdoutQueue.progressed, stderrQueue.progressed)
                consider(progress &+ nanos(limits.noProgress))
            }
            for frame in controls { consider(frame.deadline) }
            consider(outgoing?.deadline)
        }
        if signals.wakeFD < 0 {
            consider(now &+ 20_000_000)
        }
        guard let deadline = next else { return -1 }
        if deadline <= now { return 0 }
        let ms = (deadline - now + 999_999) / 1_000_000
        return Int32(min(ms, UInt64(Int32.max)))
    }

    private func nanos(_ seconds: TimeInterval) -> UInt64 { UInt64(seconds * 1_000_000_000) }
}

final class SessionSignals: @unchecked Sendable {
    struct Watch {
        let number: Int32
        let previous: sig_t?
        let source: DispatchSourceSignal

        func stop() {
            source.cancel()
            signal(number, previous)
        }
    }

    static let names: [Int32: PTYFrame.Signal] = [SIGINT: .interrupt, SIGTERM: .terminate, SIGHUP: .hangup, SIGQUIT: .quit]
    private let lock = NSLock()
    private var pending: [Int32: UInt] = [:]
    private var readFD: Int32 = -1
    private var writeFD: Int32 = -1

    var wakeFD: Int32 { readFD }

    init() {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return }
        for fd in fds {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                fds.forEach { Darwin.close($0) }
                return
            }
        }
        readFD = fds[0]
        writeFD = fds[1]
    }

    deinit {
        close()
    }

    func close() {
        let pair = lock.withLock { () -> (Int32, Int32) in
            let current = (readFD, writeFD)
            readFD = -1
            writeFD = -1
            return current
        }
        if pair.1 >= 0 { Darwin.close(pair.1) }
        if pair.0 >= 0 { Darwin.close(pair.0) }
    }

    func deliver(_ number: Int32, count: UInt = 1) {
        guard count > 0 else { return }
        lock.withLock {
            pending[number, default: 0] += count
            if writeFD >= 0 {
                var byte: UInt8 = 1
                while Darwin.write(writeFD, &byte, 1) < 0 && errno == EINTR {}
            }
        }
    }

    func watch(resize: Bool) -> [Watch] {
        let signals = Self.names.keys.sorted() + (resize ? [SIGWINCH] : [])
        return signals.map { number in
            let previous = signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
            source.setEventHandler { [weak self, weak source] in
                guard let self, let source else { return }
                self.deliver(number, count: source.data)
            }
            source.resume()
            return Watch(number: number, previous: previous, source: source)
        }
    }

    func take() -> [Int32: UInt] {
        drainWakePipe()
        return lock.withLock {
            defer { pending.removeAll(keepingCapacity: true) }
            return pending
        }
    }

    private func drainWakePipe() {
        guard readFD >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 64)
        while true {
            let n = Darwin.read(readFD, &buf, buf.count)
            if n > 0 { continue }
            if n < 0 && errno == EINTR { continue }
            break
        }
    }
}

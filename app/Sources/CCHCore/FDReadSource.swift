import Darwin
import Foundation

/// Owns the read side of one connection's fd (#111). Replaces `FileHandle.readabilityHandler` +
/// `availableData`, which raised an uncatchable NSFileHandleOperationException (EBADF) when the fd
/// was released under an in-flight handler.
///
/// A `DispatchSource` read source on its own serial queue reads with plain `recv`/`read`: EINTR is
/// retried, EAGAIN waits for the next event, EOF or any other error stops the source and calls
/// `onEnd` exactly once (no EOF event flood). `onData`/`onEnd` run on the read queue; never after
/// `cancelAndWait()` has returned.
///
/// Lifecycle: `cancelAndWait()` cancels the source and returns only once its cancel handler has run,
/// i.e. every in-flight event handler has returned and kqueue no longer watches the fd. Only then
/// may the caller drain its `SerialFDWriter` and release the fd — once; a cancelled source never
/// touches the fd again, so a reused fd number (another account's vsock connection) is safe.
public final class FDReadSource: @unchecked Sendable {
    public let fd: Int32
    private let queue: DispatchQueue
    private let source: DispatchSourceRead
    private let unregistered = DispatchGroup()
    private let isSocket: Bool
    /// Only touched on `queue`.
    private var buffer: [UInt8]
    private var ended = false

    public init(fd: Int32, label: String = "cchouse.fdreader", chunk: Int = 64 * 1024,
                onData: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable () -> Void) {
        self.fd = fd
        buffer = [UInt8](repeating: 0, count: chunk)
        var st = stat()
        isSocket = fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK
        queue = DispatchQueue(label: label)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        unregistered.enter()
        source.setEventHandler { [weak self] in
            guard let self else { return }
            switch self.readOnce() {
            case .data(let data): onData(data)
            case .wait: break
            case .end:
                self.ended = true
                self.source.cancel() // stop the EOF flood here, not in a (possibly busy) main hop
                onEnd()
            }
        }
        source.setCancelHandler { [unregistered] in unregistered.leave() }
        source.resume()
    }

    deinit {
        source.cancel()
    }

    private enum Outcome { case data(Data), wait, end }

    private func readOnce() -> Outcome {
        guard !ended, !source.isCancelled else { return .wait }
        while true {
            let n: Int = buffer.withUnsafeMutableBytes { raw in
                // MSG_DONTWAIT: never block the read queue (and so a waiting cancel) on a spurious
                // event, without changing the fd's shared O_NONBLOCK flag the writer relies on.
                isSocket ? recv(fd, raw.baseAddress, raw.count, MSG_DONTWAIT) : Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if n > 0 { return .data(Data(buffer[0..<n])) }
            if n == 0 { return .end }
            switch errno {
            case EINTR: continue
            case EAGAIN, EWOULDBLOCK: return .wait
            default: return .end
            }
        }
    }

    /// See type docs. Idempotent; must not be called from the read queue (it would wait on itself).
    public func cancelAndWait() {
        dispatchPrecondition(condition: .notOnQueue(queue))
        source.cancel()
        unregistered.wait()
    }
}

/// Owns one connection fd's reader, writer and release, and tears them down exactly once in the
/// required order: cancel the read source and wait for it to unregister → cancel and drain the
/// writer → release the fd (#111).
///
/// `tearDown()` is the explicit path (call it on the main thread: `release` usually closes a VZ
/// connection or touches main-actor state). If the owner goes away without it, `deinit` runs the
/// same sequence — synchronously when the last reference drops on main, otherwise as one block on
/// the main queue (never blocking the releasing thread on main). `release` runs at most once.
public final class FDConnection: @unchecked Sendable {
    public let reader: FDReadSource
    public let writer: SerialFDWriter
    private let lock = NSLock()
    private var release: (() -> Void)?

    public init(reader: FDReadSource, writer: SerialFDWriter, release: @escaping () -> Void) {
        self.reader = reader
        self.writer = writer
        self.release = release
    }

    /// Idempotent; must not be called from the reader's or writer's queue.
    public func tearDown() {
        guard let release = lock.withLock({ () -> (() -> Void)? in defer { self.release = nil }; return self.release }) else { return }
        Self.finish(reader, writer, release)
    }

    deinit {
        guard let release else { return }
        let reader = reader, writer = writer
        if Thread.isMainThread {
            Self.finish(reader, writer, release)
        } else {
            DispatchQueue.main.async { Self.finish(reader, writer, release) }
        }
    }

    private static func finish(_ reader: FDReadSource, _ writer: SerialFDWriter, _ release: () -> Void) {
        reader.cancelAndWait()
        writer.cancelAndDrain()
        release()
    }
}

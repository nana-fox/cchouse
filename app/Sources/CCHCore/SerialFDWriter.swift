import Darwin
import Foundation

/// Owns the write side of one connection's fd: its own serial queue and generation (Codex P1: a write
/// queued on a shared queue could land after the fd was closed and its number reused by another
/// account's vsock connection — e.g. a clipboard payload crossing accounts).
///
/// Lifecycle: `write` enqueues; `cancelAndDrain()` (1) marks the writer dead, (2) `shutdown`s the fd so
/// a write blocked on a stalled peer returns, (3) waits until every enqueued block has finished. Only
/// after it returns may the caller close the fd. A dead writer never touches the fd again.
public final class SerialFDWriter: @unchecked Sendable {
    public let fd: Int32
    public let generation: Int
    private let queue: DispatchQueue
    private let useNoSignalSend: Bool
    private let lock = NSLock()
    private var dead = false
    private var interactionGeneration = 0

    public init(fd: Int32, generation: Int, label: String = "cchouse.fdwriter") {
        self.fd = fd
        self.generation = generation
        queue = DispatchQueue(label: "\(label).\(generation)")
        // A socket shutdown can race with the cancellation check. If the socket is already
        // disconnected, setsockopt can fail, so suppress SIGPIPE per send in that case.
        // Non-socket fds return ENOTSOCK and continue to use write.
        var one: Int32 = 1
        useNoSignalSend = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) != 0
            && errno != ENOTSOCK
    }

    public var isCancelled: Bool { lock.withLock { dead } }

    /// Writes all of `data` in order. `onFailure` runs on the writer queue if the live writer
    /// encounters a write error or discards a queued interaction. A dead writer drops data silently.
    public func write(_ data: Data, interaction: Bool = false, onFailure: (@Sendable () -> Void)? = nil) {
        let admission = interaction ? lock.withLock { interactionGeneration } : nil
        queue.async { [self] in
            let (live, admitted) = lock.withLock { (!dead, admission == nil || admission == interactionGeneration) }
            guard live else { return }
            // This check commits the whole frame to the stream. Revoking interaction admission
            // after this point cannot interrupt it. Only closing the connection can do that.
            guard admitted else { onFailure?(); return }
            var off = 0
            let ok: Bool = data.withUnsafeBytes { raw in
                while off < raw.count {
                    // Re-check per chunk: cancellation may happen mid-payload.
                    if isCancelled { return true }
                    let start = raw.baseAddress! + off
                    let n = useNoSignalSend ? Darwin.send(fd, start, raw.count - off, MSG_NOSIGNAL)
                                            : Darwin.write(fd, start, raw.count - off)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
            if !ok, !isCancelled { onFailure?() }
        }
    }

    public func cancelQueuedInteractions() { lock.withLock { interactionGeneration += 1 } }

    public func afterPendingWrites(_ completion: @escaping @Sendable () -> Void) {
        queue.async(execute: completion)
    }

    /// See type docs. Idempotent; must not be called from the writer's own queue.
    public func cancelAndDrain() {
        let first: Bool = lock.withLock { defer { dead = true }; return !dead }
        if first { shutdown(fd, SHUT_RDWR) } // unblock a write stuck on a full socket buffer
        queue.sync {}
    }
}

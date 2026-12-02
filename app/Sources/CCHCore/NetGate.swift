import Foundation

/// Serializes "may this upstream be armed?" against shutdown (Codex P1: a probe that finished during
/// the stop grace period re-armed the gateway).
///
/// Every connect attempt takes a generation from `advance()`. `close()` (entering `.stopping`) bumps
/// the generation and shuts the gate *under the same lock* that `arm` holds while it calls `setProxy`.
/// So either the arm finished before `close()` returned — and the caller's subsequent `pause()` revokes
/// it — or it sees the gate closed and refuses. There is no interleaving that leaves a stopping
/// account connected.
public final class NetGate: @unchecked Sendable {
    public struct Revoked: Error, Equatable, CustomStringConvertible {
        public let generation: Int
        public var description: String { "网络已撤销（账号正在关机或已换代）" }
    }

    private let lock = NSLock()
    private var generation = 0
    private var isOpen = false

    public init() {}

    /// Boot: allow arming again (a new generation).
    @discardableResult
    public func open() -> Int { lock.withLock { isOpen = true; generation += 1; return generation } }

    /// Shutdown: from now on no attempt — old or new — may arm the upstream until `open()`.
    public func close() { lock.withLock { isOpen = false; generation += 1 } }

    /// New connect attempt; supersedes every earlier generation.
    public func advance() -> Int { lock.withLock { generation += 1; return generation } }

    public var current: Int { lock.withLock { generation } }
    public var acceptsTraffic: Bool { lock.withLock { isOpen } }

    /// Runs `body` (the `setProxy` call) only while the gate is open and `generation` is still current.
    /// Holds the lock for the duration, so `close()` cannot slip in between the check and the call.
    public func arm<T>(_ generation: Int, _ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard isOpen, generation == self.generation else { throw Revoked(generation: generation) }
        return try body()
    }
}

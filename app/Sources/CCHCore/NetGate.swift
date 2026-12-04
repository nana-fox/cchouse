import Foundation

/// Checks whether an upstream can still be armed. Callers check on the same queue that orders
/// setProxy and pause. Closing or advancing invalidates queued attempts; a subsequent pause
/// revokes any command already admitted. The lock covers only the generation and open flag.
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

    public func admit(_ generation: Int) throws {
        try lock.withLock {
            guard isOpen, generation == self.generation else { throw Revoked(generation: generation) }
        }
    }
}

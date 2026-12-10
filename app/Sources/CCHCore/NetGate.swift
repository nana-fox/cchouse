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
    private var publicationAllowed = true
    private var onRevoke: (@Sendable () -> Void)?

    public init() {}

    /// Boot: allow arming again (a new generation).
    @discardableResult
    public func open() -> Int { lock.withLock { isOpen = true; return revokeLocked() } }

    /// Shutdown: from now on no attempt — old or new — may arm the upstream until `open()`.
    public func close() { lock.withLock { isOpen = false; _ = revokeLocked() } }

    /// New connect attempt; supersedes every earlier generation.
    public func advance() -> Int { lock.withLock { revokeLocked() } }

    public func advance(ifCurrent expected: Int) -> Int? {
        lock.withLock {
            guard isOpen, generation == expected else { return nil }
            return revokeLocked()
        }
    }

    /// Called under the gate lock. The callback may synchronously close account streams and
    /// must never call back into NetGate or wait for the VM queue.
    public func onRevocation(_ callback: @escaping @Sendable () -> Void) {
        lock.withLock { onRevoke = callback }
    }

    public func publish(ifCurrent expected: Int, _ body: () -> Void) {
        lock.withLock {
            if isOpen, generation == expected, publicationAllowed { body() }
        }
    }

    /// Rust has already stopped forwarding for this arming. Revoke companion flows before the
    /// main actor reconciles the gateway state, without changing its command generation.
    public func revokeForwarding(ifCurrent expected: Int) {
        lock.withLock {
            guard isOpen, generation == expected else { return }
            publicationAllowed = false
            onRevoke?()
        }
    }

    private func revokeLocked() -> Int {
        generation += 1
        publicationAllowed = true
        onRevoke?()
        return generation
    }

    public var current: Int { lock.withLock { generation } }
    public var acceptsTraffic: Bool { lock.withLock { isOpen } }

    public func forwardingIsCurrent(_ expected: Int) -> Bool {
        lock.withLock { isOpen && publicationAllowed && generation == expected }
    }

    public func admit(_ generation: Int) throws {
        try lock.withLock {
            guard isOpen, generation == self.generation else { throw Revoked(generation: generation) }
        }
    }
}

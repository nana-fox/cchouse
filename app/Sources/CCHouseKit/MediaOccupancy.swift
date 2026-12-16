import Foundation

/// Writable-disk stop proof shared by every VM path (#480).
///
/// A VM whose stop Virtualization.framework never confirmed may still hold its writable media
/// open. Its claim keeps the VM instance, its delegate, the media paths and the owning permit
/// alive here, independently of any `Task`, until VZ reports a terminal state or the process
/// exits. While a claim overlaps a path, nothing may boot from, swap, recover or delete it.
/// Reads are lock-protected so nonisolated cleanup can stay conservative; settling runs on main.
final class MediaOccupancy: @unchecked Sendable {
    static let shared = MediaOccupancy()

    final class Claim: @unchecked Sendable {
        let instance: ObjectIdentifier
        let media: [String]
        /// Owner identity at the time the stop went unconfirmed (nil for an unowned stop).
        let permit: AccountTxn.Permit?
        fileprivate let retained: [AnyObject]
        fileprivate let isTerminal: @MainActor () -> Bool
        /// Runs once, when this instance is first seen terminal (delegate, stop callback or poll).
        fileprivate let onSettle: (@MainActor () -> Void)?

        fileprivate init(instance: ObjectIdentifier, media: [String], permit: AccountTxn.Permit?,
                         retained: [AnyObject], isTerminal: @escaping @MainActor () -> Bool,
                         onSettle: (@MainActor () -> Void)?) {
            self.instance = instance
            self.media = media
            self.permit = permit
            self.retained = retained
            self.isTerminal = isTerminal
            self.onSettle = onSettle
        }
    }

    private struct Waiter {
        let path: String
        let body: @MainActor () -> Void
    }

    nonisolated static let pollInterval: Duration = .seconds(1)

    private let lock = NSLock()
    private var claims: [ObjectIdentifier: Claim] = [:]
    private var waiters: [UUID: Waiter] = [:]
    private var polling = false

    init() {}

    /// Records an unstopped VM. A second report for the same instance joins the first claim, so
    /// one VM never settles twice.
    @MainActor @discardableResult
    func hold(instance: ObjectIdentifier, media: [URL], permit: AccountTxn.Permit?,
              retaining: [AnyObject], isTerminal: @escaping @MainActor () -> Bool,
              onSettle: (@MainActor () -> Void)? = nil) -> Claim {
        let claim: Claim = lock.withLock {
            if let existing = claims[instance] { return existing }
            let claim = Claim(instance: instance, media: media.map(Self.key), permit: permit,
                              retained: retaining, isTerminal: isTerminal, onSettle: onSettle)
            claims[instance] = claim
            return claim
        }
        NSLog("cchouse: VM stop unconfirmed; holding its writable media until Virtualization.framework stops it")
        startPolling()
        return claim
    }

    /// Whether any unstopped VM holds `url`, a path inside it, or a directory containing it.
    func occupies(_ url: URL) -> Bool {
        // Lifecycle admission asks on every UI refresh; skip path resolution in the common case.
        if isEmpty { return false }
        let path = Self.key(url)
        return lock.withLock { claims.values.contains { $0.media.contains { Self.overlaps($0, path) } } }
    }

    /// Owner identities recorded by the claims overlapping `url`.
    func owners(of url: URL) -> [AccountTxn.Permit] {
        let path = Self.key(url)
        return lock.withLock {
            claims.values.filter { $0.media.contains { Self.overlaps($0, path) } }.compactMap(\.permit)
        }
    }

    var isEmpty: Bool { lock.withLock { claims.isEmpty } }

    /// Runs `body` once, on main, when no claim overlaps `url` any longer (immediately if none does).
    @MainActor
    func whenReleased(_ url: URL, _ body: @escaping @MainActor () -> Void) {
        guard occupies(url) else { body(); return }
        lock.withLock { waiters[UUID()] = Waiter(path: Self.key(url), body: body) }
    }

    /// Settles claims whose VM reached a terminal state, then wakes waiters whose media is free.
    /// Each claim settles once: it leaves the table under the lock before its owner hears of it.
    @MainActor
    func refresh() {
        let current = lock.withLock { Array(claims.values) }
        let terminal = current.filter { $0.isTerminal() }
        var settled: [Claim] = []
        let ready: [@MainActor () -> Void] = lock.withLock {
            for claim in terminal where claims[claim.instance] === claim {
                claims[claim.instance] = nil
                settled.append(claim)
            }
            let free = waiters.filter { _, waiter in
                !claims.values.contains { $0.media.contains { Self.overlaps($0, waiter.path) } }
            }
            free.keys.forEach { waiters[$0] = nil }
            return free.values.map(\.body)
        }
        settled.forEach { $0.onSettle?() }
        ready.forEach { $0() }
    }

    @MainActor
    private func startPolling() {
        let start: Bool = lock.withLock {
            guard !polling else { return false }
            polling = true
            return true
        }
        guard start else { return }
        Task { @MainActor [self] in
            while true {
                try? await Task.sleep(for: Self.pollInterval)
                refresh()
                let done: Bool = lock.withLock {
                    if claims.isEmpty { polling = false }
                    return !polling
                }
                if done { return }
            }
        }
    }

    private static func key(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func overlaps(_ a: String, _ b: String) -> Bool {
        a == b || a.hasPrefix(b.hasSuffix("/") ? b : b + "/") || b.hasPrefix(a.hasSuffix("/") ? a : a + "/")
    }
}

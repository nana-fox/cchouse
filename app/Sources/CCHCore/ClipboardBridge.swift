import Foundation

/// Host→guest clipboard decisions for the app (pure; AppModel owns one and supplies the pasteboard).
///
/// Besides `ClipboardPolicy` (sync on, app active, key window, selected account, browser visible),
/// a push needs the user's own presence: when the browser was brought forward *programmatically* —
/// the guest sending `oauth_url`, a link from guest terminal output — host→guest sync for that
/// account is suspended until a real user gesture (click / key in the guest view, or the user picking
/// a tab). Otherwise a guest could pull focus and receive whatever the user last copied (Codex P1).
public struct ClipboardBridge: Sendable {
    public enum HostPush: Equatable, Sendable {
        case none
        case tooLarge
        case send(GuestProtocol.Request)
    }

    private var suspended: Set<AccountID> = []
    private var lastPushed: [AccountID: Int] = [:]

    public init() {}

    /// The app focused `id`'s browser on its own (not on a user action).
    public mutating func programmaticFocus(_ id: AccountID) { suspended.insert(id) }

    /// A real user gesture in / towards `id`'s browser re-enables host→guest sync.
    public mutating func userGesture(_ id: AccountID) { suspended.remove(id) }

    public func isSuspended(_ id: AccountID) -> Bool { suspended.contains(id) }

    /// What to send for the current pasteboard (`changeCount`, lazily read `text`), if anything.
    /// A pasteboard state is only consumed when it is actually allowed to go out.
    public mutating func hostPush(for id: AccountID, context: ClipboardPolicy.Context, guestConnected: Bool,
                                  changeCount: Int, text: () -> String?) -> HostPush {
        guard ClipboardPolicy.mayExchange(context), guestConnected, !suspended.contains(id),
              lastPushed[id] != changeCount else { return .none }
        lastPushed[id] = changeCount
        guard let t = text(), !t.isEmpty else { return .none }
        guard ClipboardPolicy.fitsHostToGuest(t) else { return .tooLarge }
        return .send(.clipboardSet(t))
    }

    /// The guest just wrote the host pasteboard (now at `changeCount`): don't echo it back.
    public mutating func guestWrote(_ id: AccountID, changeCount: Int) { lastPushed[id] = changeCount }

    /// Keep a newer host or guest update when the previous send fails asynchronously.
    public mutating func hostPushFailed(for id: AccountID, changeCount: Int) {
        if lastPushed[id] == changeCount { lastPushed.removeValue(forKey: id) }
    }
}

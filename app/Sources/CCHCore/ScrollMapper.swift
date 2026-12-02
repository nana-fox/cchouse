import Foundation

/// Maps macOS precise (trackpad / Magic Mouse, incl. momentum) scroll deltas onto the guest.
///
/// Wire units are `REL_WHEEL_HI_RES` (120 = one detent, `GuestProtocol.Request.scroll`), with Linux
/// signs: `dy > 0` scrolls up (content moves down), `dx > 0` scrolls right. NSEvent's
/// `scrollingDeltaY` already follows the user's natural-scrolling setting and has the same sign as
/// `dy`; `scrollingDeltaX` is the opposite of `dx`.
///
/// Fractions are carried between events so slow swipes still add up; nothing is dropped or rounded
/// away. The fallback path (guestd without the uinput op) emits whole wheel *lines* instead
/// (3 lines per 120 units, the classic X11 detent).
public struct ScrollMapper: Sendable, Equatable {
    /// Host points per detent: 40pt of finger travel ≈ one wheel click (Chromium ≈ 3 lines).
    public static let pointsPerDetent = 40.0
    public static let unitsPerDetent = 120.0
    public static let linesPerDetent = 3.0

    private var ux = 0.0, uy = 0.0

    public init() {}

    /// Adds one NSEvent's `scrollingDeltaX/Y` (points).
    public mutating func add(scrollingDeltaX: Double, scrollingDeltaY: Double) {
        let k = Self.unitsPerDetent / Self.pointsPerDetent
        ux += -scrollingDeltaX * k
        uy += scrollingDeltaY * k
    }

    public mutating func reset() { ux = 0; uy = 0 }

    /// Whole hi-res units ready to send (clamped per request; the rest stays queued), or nil.
    public mutating func takeUnits(max: Int = GuestProtocol.Request.scrollMax) -> (dx: Int, dy: Int)? {
        let dx = Self.clamp(ux.rounded(.towardZero), max), dy = Self.clamp(uy.rounded(.towardZero), max)
        guard dx != 0 || dy != 0 else { return nil }
        ux -= Double(dx); uy -= Double(dy)
        return (dx, dy)
    }

    /// Whole wheel lines for the fallback path (same signs as `takeUnits`), or nil.
    public mutating func takeLines(max: Int = 60) -> (dx: Int, dy: Int)? {
        let perLine = Self.unitsPerDetent / Self.linesPerDetent
        let dx = Self.clamp((ux / perLine).rounded(.towardZero), max), dy = Self.clamp((uy / perLine).rounded(.towardZero), max)
        guard dx != 0 || dy != 0 else { return nil }
        ux -= Double(dx) * perLine; uy -= Double(dy) * perLine
        return (dx, dy)
    }

    private static func clamp(_ v: Double, _ m: Int) -> Int { Int(Swift.max(-Double(m), Swift.min(Double(m), v))) }
}

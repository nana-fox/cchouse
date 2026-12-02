import AppKit
import CCHCore
import Virtualization

/// The embedded guest Chromium: scanout in the screen's real pixels (1x or 2x), live resize, ⌘ shortcuts go to the guest
/// (guest maps Super→Ctrl), ⌘⇧I opens the native IME bar, ⌘V pushes the host clipboard first.
final class GuestDisplayView: VZVirtualMachineView {
    weak var runtime: AccountRuntime?
    /// Host-reserved shortcuts that stay with the app menu.
    private static let hostKeys: Set<String> = ["q", ",", "h", "m", "`"]

    init(runtime: AccountRuntime) {
        self.runtime = runtime
        super.init(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        capturesSystemKeys = true
        automaticallyReconfiguresDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // 1x ↔ 2x: tell the guest when the window lands on a screen with another backing scale.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        runtime?.screenChanged(window?.screen)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        runtime?.screenChanged(window?.screen)
    }

    private var isFocused: Bool {
        guard let fr = window?.firstResponder as? NSView else { return false }
        return fr === self || fr.isDescendant(of: self)
    }

    // Real input in this view is the user gesture that re-enables host→guest clipboard sync after a
    // programmatic focus (AppModel.noteUserGesture). Focus changes alone never count.
    private func noteGesture() { if let runtime { AppModel.shared?.noteUserGesture(runtime) } }

    override func mouseDown(with event: NSEvent) { noteGesture(); super.mouseDown(with: event) }
    override func rightMouseDown(with event: NSEvent) { noteGesture(); super.rightMouseDown(with: event) }
    override func keyDown(with event: NSEvent) { noteGesture(); super.keyDown(with: event) }

    // MARK: scrolling

    private var scroll = ScrollMapper()
    private var flushScheduled = false
    /// Host-side GuestChannel failures (not an answer from guestd): never a reason to fall back for good.
    private static let transientErrors: Set<String> = ["账号环境尚未就绪", "账号环境响应超时", "账号环境连接已断开", "写入失败"]

    /// Precise deltas (trackpad, Magic Mouse, incl. the momentum phase) go to guestd's uinput hi-res
    /// wheel over vsock 1024 (`{"op":"scroll"}`); if that op is unavailable they are accumulated and
    /// replayed as whole wheel lines. Classic mouse wheels keep VZ's own handling.
    override func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas, let rt = runtime, rt.vmState == .running else {
            super.scrollWheel(with: event); return
        }
        if event.phase == .began || event.phase == .mayBegin { scroll.reset() }
        scroll.add(scrollingDeltaX: Double(event.scrollingDeltaX), scrollingDeltaY: Double(event.scrollingDeltaY))
        if rt.guestScroll == .fallback || !rt.guest.isConnected {
            emitLines()
        } else if !flushScheduled {
            flushScheduled = true
            // Coalesce to ~120 Hz: one request per display frame at most.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 120) { [weak self] in self?.flushScroll() }
        }
    }

    private func flushScroll() {
        flushScheduled = false
        guard let rt = runtime else { return }
        if rt.guestScroll == .fallback { emitLines(); return }
        while let (dx, dy) = scroll.takeUnits() {
            rt.guest.send(.scroll(dx: dx, dy: dy), timeout: 2) { [weak self, weak rt] r in
                guard let rt else { return }
                switch r {
                case .success: rt.guestScroll = .uinput
                case .failure(let e):
                    guard !Self.transientErrors.contains("\(e)") else { return }
                    if rt.guestScroll != .fallback { NSLog("cchouse: guest scroll unavailable, using wheel-line fallback") }
                    rt.guestScroll = .fallback
                    // Replay this batch so the first gesture on an older guestd isn't lost.
                    self?.scroll.add(scrollingDeltaX: -Double(dx) * ScrollMapper.pointsPerDetent / ScrollMapper.unitsPerDetent,
                                     scrollingDeltaY: Double(dy) * ScrollMapper.pointsPerDetent / ScrollMapper.unitsPerDetent)
                    self?.emitLines()
                }
            }
        }
    }

    /// Fallback: whole wheel lines as synthetic line-unit wheel events through VZ's own pointer path.
    private func emitLines() {
        while let (dx, dy) = scroll.takeLines() {
            // CG wheel1 > 0 scrolls up (same as dy); wheel2 > 0 scrolls left (opposite of dx).
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                   wheel1: Int32(dy), wheel2: Int32(-dx), wheel3: 0),
                  let ns = NSEvent(cgEvent: cg) else { return }
            super.scrollWheel(with: ns)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isFocused, event.type == .keyDown, event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        noteGesture()
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let shift = event.modifierFlags.contains(.shift)
        if shift && key == "i" {
            AppModel.shared?.toggleIME()
            return true
        }
        if Self.hostKeys.contains(key) && !shift {
            return false // let the main menu handle Quit / Preferences / Hide / Minimize
        }
        if key == "v" && !shift, let runtime, let model = AppModel.shared {
            model.pushHostClipboard(to: runtime) { [weak self] in self?.keyDown(with: event) }
            return true
        }
        keyDown(with: event) // ⌘C/L/T/W/R/A/Z/F… → guest (Ctrl via xkb altwin:ctrl_win)
        return true
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let runtime { AppModel.shared?.pushHostClipboard(to: runtime, completion: nil) }
        return ok
    }
}

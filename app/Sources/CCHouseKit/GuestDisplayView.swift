import AppKit
import CCHCore
import Virtualization

/// The embedded guest Chromium: scanout in the screen's real pixels (1x or 2x), live resize, ⌘ shortcuts go to the guest
/// (guest maps Super→Ctrl), ⌘⇧I opens the native IME bar, ⌘V / ⌘⇧V pushes the host clipboard first.
/// Typing in an editable guest field goes through the macOS input method (NSTextInputClient): preedit / commit / reset
/// travel as `ime_*` ops to the guest IBus bridge, which draws the composition. Plain ASCII, password fields and every
/// key outside an editable field stay HID.
final class GuestDisplayView: VZVirtualMachineView {
    weak var runtime: AccountRuntime?
    /// Main-menu items kept from the guest, each with exactly its buildMainMenu() modifier mask: 退出 / 设置 / 隐藏 /
    /// 最小化 and 视图 ⌘1/⌘2/⌘3. Any other chord on these keys (⌥⌘1, ⌥⌘,, ⌃⌘Q…) has no menu item and reaches the guest.
    private static let hostKeys: Set<String> = ["q", ",", "h", "m"]

    /// Whether a ⌘ key equivalent belongs to the host menu instead of the guest browser.
    static func isHostShortcut(key: String, modifiers: NSEvent.ModifierFlags,
                               tabs: [AppModel.Tab] = AppModel.Tab.standard) -> Bool {
        let mods = modifiers.intersection([.command, .shift, .option, .control])
        let key = key.lowercased()
        if mods == .command, hostKeys.contains(key) || tabs.contains(where: { $0.keyEquivalent == key }) { return true }
        return key == "r" && mods == [.command, .shift] // 从备份恢复环境…
    }

    private var workspaceTabs: [AppModel.Tab] {
        guard let model = AppModel.shared, model.selected === runtime else { return AppModel.Tab.standard }
        return model.visibleTabs
    }

    init(runtime: AccountRuntime) {
        self.runtime = runtime
        super.init(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        // ⌘Space / Ctrl+Space must reach macOS to switch the input source.
        capturesSystemKeys = false
        automaticallyReconfiguresDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // 1x ↔ 2x: tell the guest when the window lands on a screen with another backing scale.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleDisplayCheck()
        if window == nil {
            discardQueuedInput()
            discardComposition()
            return
        }
        if let rt = runtime, let screen = window?.screen {
            reportScreenChanged(rt, screen)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        scheduleDisplayCheck()
        if let rt = runtime, let screen = window?.screen {
            reportScreenChanged(rt, screen)
        }
        // The guest caret is in pixels: another backing scale moves it in points.
        invalidateCaretCoordinates()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        super.setFrameSize(newSize)
        if Self.shouldCheckFrameChange(from: oldSize, to: frame.size, inLiveResize: inLiveResize) {
            scheduleDisplayCheck()
        }
    }

    static func shouldCheckFrameChange(from old: NSSize, to new: NSSize, inLiveResize: Bool) -> Bool {
        !inLiveResize && old != new
    }

    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        // A pause while holding the window edge is not the end of a resize.
        displayCheck?.cancel()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        scheduleDisplayCheck()
    }

    /// Give VZ automatic resizing the first turn. A matching VZ size only confirms the
    /// requested mode, not the mode X11 actually adopted after a DRM hotplug.
    private var displayCheck: Task<Void, Never>?
    func scheduleDisplayCheck() {
        displayCheck?.cancel()
        guard window != nil, virtualMachine != nil else { return }
        displayCheck = Task { [weak self] in
            for attempt in 0...2 {
                do { try await Task.sleep(for: .milliseconds(attempt == 0 ? 300 : 700)) } catch { return }
                guard let self, !Task.isCancelled, !self.inLiveResize, let runtime = self.attachedRuntime,
                      let display = self.virtualMachine?.graphicsDevices.first?.displays.first else { return }
                let pixels = self.convertToBacking(self.bounds).size
                guard pixels.width > 0, pixels.height > 0 else { return }
                guard attempt < 2, let target = DisplayMetrics.repairSize(backing: pixels, current: display.sizeInPixels) else {
                    runtime.syncDisplayScale()
                    return
                }
                try? display.reconfigure(sizeInPixels: target)
            }
        }
    }

    private var isFocused: Bool {
        guard let fr = window?.firstResponder as? NSView else { return false }
        return fr === self || fr.isDescendant(of: self)
    }

    /// Tests only: stands in for an attached, running VM (`swift test` cannot boot one).
    var inputRuntimeOverride: AccountRuntime?
    /// Tests only: receives the HID events that would otherwise go to the VM.
    var hidEventSink: ((NSEvent) -> Void)?
    /// Pushes the host clipboard to the guest, then calls back (tests stand in for AppModel and the vsock round trip).
    var pushClipboard: (AccountRuntime, @escaping () -> Void) -> Void = { rt, done in
        if let model = AppModel.shared { model.pushHostClipboard(to: rt, beforePaste: done) } else { done() }
    }
    /// Opens / closes the native IME bar (tests count the calls).
    var toggleIMEAction: () -> Void = { AppModel.shared?.toggleIME() }
    /// Reports the view's current screen to the runtime (tests observe screen updates without mixed-DPI hardware).
    var reportScreenChanged: (AccountRuntime, NSScreen) -> Void = { rt, screen in
        rt.screenChanged(screen)
    }
    /// Tests only: stands in for `inputContext?.handleEvent(_:)` so IME callback sequences can be driven headlessly.
    var imeEventHandler: ((NSEvent) -> Bool)?
    /// How often the candidate-window position was invalidated (tests observe it).
    private(set) var caretInvalidations = 0

    private var inputRuntime: AccountRuntime? {
        if let inputRuntimeOverride { return inputRuntimeOverride }
        guard let runtime = attachedRuntime, runtime.lifecycleRefusal == nil else { return nil }
        if let model = AppModel.shared, model.selected !== runtime { return nil }
        return runtime
    }

    private var attachedRuntime: AccountRuntime? {
        if let inputRuntimeOverride { return inputRuntimeOverride }
        guard window != nil, let runtime, runtime.vmState == .running,
              let virtualMachine, runtime.vm === virtualMachine else { return nil }
        return runtime
    }

    /// The view is cached across upgrades, stops and account switches. A new attachment must not
    /// inherit a scheduled wheel batch or a delayed shortcut from the previous attachment.
    func setGuestMachine(_ machine: VZVirtualMachine?) {
        guard virtualMachine !== machine else { return }
        invalidateShortcutRouting()
        virtualMachine = machine
        scheduleDisplayCheck()
    }

    private func discardQueuedInput() {
        inputEpoch = UUID()
        flushScheduled = false
        scroll.reset()
        inputQueue.reset()
        suppressedKeyCodes.removeAll()
        pressedHIDKeyCodes.removeAll()
        heldHIDKeys.removeAll()
        hostKeyCodes.removeAll()
    }

    func invalidateShortcutRouting() {
        releaseHeldKeys()
        discardQueuedInput()
        discardComposition()
    }

    // Real input in this view is the user gesture that re-enables host→guest clipboard sync after a
    // programmatic focus (AppModel.noteUserGesture). Focus changes alone never count.
    private func noteGesture() { if let runtime { AppModel.shared?.noteUserGesture(runtime) } }

    override func mouseDown(with event: NSEvent) { if inputRuntime != nil { noteGesture(); noteClick(event); super.mouseDown(with: event) } }
    override func rightMouseDown(with event: NSEvent) { if inputRuntime != nil { noteGesture(); super.rightMouseDown(with: event) } }

    // MARK: keyboard & input method

    private lazy var textInputContext = NSTextInputContext(client: self)
    override var inputContext: NSTextInputContext? { textInputContext }

    private var inputQueue = GuestInputQueue<NSEvent>()
    /// keyDowns the input method consumed: their keyUp must not reach the guest either.
    private var suppressedKeyCodes: Set<UInt16> = []
    /// keyDowns sent (or queued) as HID: their keyUp must reach the guest even if the input method took over
    /// the key's later repeats, or the guest would see the key stuck down.
    private var pressedHIDKeyCodes: Set<UInt16> = []
    /// keyDowns already sent as HID whose keyUp has not been sent yet.
    private var heldHIDKeys: [UInt16: NSEvent] = [:]
    /// Keys whose press the host took (⇧⌘I, a menu shortcut, a dropped paste): their repeats and keyUp stay off the
    /// guest until release, even once a modifier was let go while the key was still held.
    private var hostKeyCodes: Set<UInt16> = []
    private var lastCapsLockOn = false
    private var lastIMEState = GuestIMEState.inactive

    private var markedText = NSMutableAttributedString()
    private var markedSelection = NSRange(location: 0, length: 0)
    /// Focus generation the open composition belongs to; every `ime_*` request for it carries this.
    private var activeCompositionGeneration: UInt64 = 0
    /// Text the input method committed while handling the current keyDown (nil outside keyDown).
    private var keyDownCommitted: String?
    private var keyDownGeneration: UInt64 = 0
    private var keyDownDidFlushCommit = false
    private var keyDownDidCommand = false

    /// Where the candidate window goes without a guest caret: the last click, or the address bar after ⌘L.
    private(set) var caretAnchor: NSRect?

    private func noteClick(_ event: NSEvent) {
        if hasMarkedText() { discardComposition() }
        let p = convert(event.locationInWindow, from: nil)
        setCaretAnchor(NSRect(x: p.x, y: p.y - 10, width: 2, height: 20))
    }

    private func setCaretAnchor(_ anchor: NSRect) {
        caretAnchor = anchor
        invalidateCaretCoordinates()
    }

    private func invalidateCaretCoordinates() {
        caretInvalidations += 1
        inputContext?.invalidateCharacterCoordinates()
    }

    override func keyDown(with event: NSEvent) {
        if event.isARepeat {
            // A repeat continues its press and keeps that press's owner, whatever modifiers are down by now: ⇧⌘ added
            // to a held `i` never turns it into the host's ⇧⌘I, and ⇧ let go never hands ⇧⌘I to the guest.
            if hostKeyCodes.contains(event.keyCode) { return }
            if !pressedHIDKeyCodes.contains(event.keyCode) && !suppressedKeyCodes.contains(event.keyCode) {
                // Its keyDown never reached this view, or was dropped with the focus (a canceled paste): the rest
                // of the press, keyUp included, stays off the guest. The next fresh keyDown is the guest's again.
                hostKeyCodes.insert(event.keyCode)
                return
            }
        } else {
            // A fresh press starts a new owner: whatever an earlier press of this key left behind (an orphan repeat
            // whose keyUp went to another window) must not swallow this press's release.
            hostKeyCodes.remove(event.keyCode)
            suppressedKeyCodes.remove(event.keyCode)
            if routeHostShortcut(event) { return }
        }
        guard let rt = inputRuntime else { return }
        noteGesture()
        let flags = event.modifierFlags
        if flags.contains(.command) {
            if hasMarkedText() { discardComposition() }
            if !event.isARepeat, handleGuestCommandKey(event, runtime: rt) { return }
        }
        let wasMarked = hasMarkedText()
        if GuestIME.shouldBypassIME(hasMarkedText: wasMarked, hasCommand: flags.contains(.command), hasControl: flags.contains(.control))
            || !GuestIME.shouldUseIMEForCurrentState(imeState: rt.imeState, hasMarkedText: wasMarked) {
            forwardHIDKeyDown(event)
            return
        }
        let generation = wasMarked ? activeCompositionGeneration : rt.imeState.generation
        keyDownCommitted = ""
        keyDownGeneration = generation
        keyDownDidFlushCommit = false
        keyDownDidCommand = false
        let handled = imeEventHandler?(event) ?? inputContext?.handleEvent(event) ?? false
        let committed = keyDownCommitted ?? ""
        let didFlushCommit = keyDownDidFlushCommit
        keyDownCommitted = nil
        keyDownGeneration = 0
        keyDownDidFlushCommit = false
        let decision = GuestIME.decideKeyDown(wasMarked: wasMarked || didFlushCommit, isMarkedNow: hasMarkedText(),
                                              committedText: committed, didCommand: keyDownDidCommand,
                                              handledByIME: handled, eventCharacters: event.characters,
                                              hasOptionModifier: flags.contains(.option))
        switch decision {
        case .forwardHID:
            forwardHIDKeyDown(event)
        case .commit(let text):
            suppressedKeyCodes.insert(event.keyCode)
            guard generation > 0 else { return }
            runQueuedActions(inputQueue.enqueueCommit(text, generation: generation))
        case .consume:
            suppressedKeyCodes.insert(event.keyCode)
        }
    }

    /// While the view is first responder, VZVirtualMachineView's own local key monitor hands ⌘ keys straight to
    /// keyDown, so NSApp never tries them as key equivalents: the host shortcuts go to the main menu from here.
    /// Swallowed even when the item is disabled (open sheet, no runtime yet); their keyUp stays off the guest too.
    private func routeHostShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              Self.isHostShortcut(key: event.charactersIgnoringModifiers ?? "", modifiers: event.modifierFlags,
                                  tabs: workspaceTabs) else { return false }
        claimHostKey(event)
        if event.charactersIgnoringModifiers == AppModel.Tab.application.keyEquivalent {
            guard AppModel.shared?.canSelectWorkspaceTab(.application) == true else { return true }
            AppDelegate.shared?.updateWorkspaceMenu()
        }
        _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
        return true
    }

    /// The guest ⌘ shortcuts that need host work first (fresh presses only: a repeat keeps its press's owner). They
    /// arrive here, not in performKeyEquivalent, because a real VM view's key monitor hands ⌘ keys straight to keyDown.
    /// Returns true when the key is handled (or held back);
    /// false sends it on as HID (⌘C/L/T/W/R/A/Z/F… → guest Ctrl via xkb altwin:ctrl_win).
    private func handleGuestCommandKey(_ event: NSEvent, runtime rt: AccountRuntime) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch (key, mods) {
        case ("l", .command):
            // Chromium focuses the address bar; the candidate window follows it until the guest reports a caret.
            setCaretAnchor(NSRect(x: min(160, bounds.width / 4), y: max(0, bounds.height - 48), width: 2, height: 20))
            return false
        case ("i", [.command, .shift]):
            // Host IME bar: no transition of this press reaches the guest (its repeats stop at hostKeyCodes).
            claimHostKey(event)
            toggleIMEAction()
            return true
        case ("v", .command), ("v", [.command, .shift]):
            // Both ⌘V (paste) and ⌘⇧V (paste without formatting) sync the host clipboard first.
            // Repeats go out as plain HID behind it, never re-pushing. The clipboard push holds the input queue:
            // the ⌘/⇧ release, V's keyUp and later keys all wait behind V.
            hostKeyCodes.remove(event.keyCode)
            suppressedKeyCodes.remove(event.keyCode)
            pressedHIDKeyCodes.insert(event.keyCode)
            runQueuedActions(inputQueue.enqueuePaste(event))
            return true
        default:
            return false
        }
    }

    /// A fresh press the host takes. A guest press of the same key still outstanding (its keyUp went to another window,
    /// or its keyDown is still queued behind an `ime_*` request or a paste) is released first, in queue order, so the
    /// guest never keeps it stuck down.
    private func claimHostKey(_ event: NSEvent) {
        if pressedHIDKeyCodes.remove(event.keyCode) != nil, inputRuntime != nil,
           let up = NSEvent.keyEvent(with: .keyUp, location: event.locationInWindow, modifierFlags: [],
                                     timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                                     characters: event.characters ?? "",
                                     charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                                     isARepeat: false, keyCode: event.keyCode) {
            runQueuedActions(inputQueue.enqueueHIDKeyUp(up))
        }
        suppressedKeyCodes.remove(event.keyCode)
        hostKeyCodes.insert(event.keyCode)
    }

    /// A key is owned by exactly one side: hostKeyCodes and pressedHIDKeyCodes never share a key code.
    private func forwardHIDKeyDown(_ event: NSEvent) {
        hostKeyCodes.remove(event.keyCode)
        suppressedKeyCodes.remove(event.keyCode)
        pressedHIDKeyCodes.insert(event.keyCode)
        runQueuedActions(inputQueue.enqueueHIDKeyDown(event))
    }

    override func keyUp(with event: NSEvent) {
        guard inputRuntime != nil else { return }
        if hostKeyCodes.remove(event.keyCode) != nil { return }
        suppressedKeyCodes.remove(event.keyCode)
        // Only a key the guest saw go down is released there, even if the input method ate its later repeats.
        // An orphan keyUp (pressed before this view had the input, or dropped with the focus) stays off the guest.
        guard pressedHIDKeyCodes.remove(event.keyCode) != nil else { return }
        runQueuedActions(inputQueue.enqueueHIDKeyUp(event))
    }

    override func flagsChanged(with event: NSEvent) {
        guard inputRuntime != nil else { return }
        // Lets Sogou / WeChat / Squirrel toggle 中/英 on a lone Shift.
        _ = inputContext?.handleEvent(event)
        // A short Caps Lock press that macOS spent on switching the input source leaves capsLock unchanged.
        if GuestIME.shouldSuppressCapsLockFlagsChanged(keyCode: event.keyCode, capsLockOn: event.modifierFlags.contains(.capsLock),
                                                       lastCapsLockOn: &lastCapsLockOn) { return }
        // Queued like a key so a modifier never overtakes keys still waiting behind a commit.
        runQueuedActions(inputQueue.enqueueHIDKeyDown(event))
    }

    private final class SyncSendState {
        var sending = true
        var finishedSynchronously = false
    }

    /// Runs queue output in order. An `ime_*` request or a paste's clipboard push holds the queue until it is answered;
    /// either may answer synchronously (validation, not connected, nothing to push), which is handled by looping here,
    /// never by recursion.
    private func runQueuedActions(_ actions: [GuestInputQueue<NSEvent>.Action]) {
        var batch = actions
        while !batch.isEmpty {
            guard let rt = inputRuntime else {
                inputQueue.reset()
                return
            }
            var next: [GuestInputQueue<NSEvent>.Action] = []
            for action in batch {
                let request: GuestProtocol.Request?
                var pasteKey: NSEvent?
                switch action {
                case .hidKeyDown(let e):
                    if e.type != .flagsChanged { heldHIDKeys[e.keyCode] = e }
                    sendHID(e)
                    continue
                case .hidKeyUp(let e):
                    heldHIDKeys.removeValue(forKey: e.keyCode)
                    sendHID(e)
                    continue
                case .preedit(let text, let begin, let end, let generation):
                    request = .imePreedit(text: text, cursorBegin: begin, cursorEnd: end, generation: generation)
                case .commit(let text, let generation):
                    request = .imeCommit(text, generation: generation)
                case .reset(let generation):
                    request = .imeReset(generation: generation)
                case .paste(let e):
                    request = nil
                    pasteKey = e
                }
                let state = SyncSendState()
                let epoch = inputEpoch
                let finish = { [weak self] in
                    guard let self, self.inputEpoch == epoch else { return }
                    if let e = pasteKey, self.inputRuntime === rt {
                        // The host clipboard reached the guest (or could not): now the paste itself.
                        self.heldHIDKeys[e.keyCode] = e
                        self.sendHID(e)
                    }
                    if state.sending {
                        state.finishedSynchronously = true
                    } else {
                        self.finishInFlightRequest()
                    }
                }
                if let request {
                    rt.guest.send(request) { [weak self] r in
                        if let self, self.inputEpoch == epoch, case .imeCommit = request, case .failure(let e) = r,
                           let message = GuestIME.commitErrorToast(for: e) {
                            AppModel.shared?.showToast(message)
                        }
                        finish()
                    }
                } else {
                    pushClipboard(rt, finish)
                }
                state.sending = false
                // The queue stops after a request or paste, so this is the last action of the batch.
                if state.finishedSynchronously, inputEpoch == epoch { next = inputQueue.requestDidFinish() }
            }
            batch = next
        }
    }

    private func finishInFlightRequest() {
        runQueuedActions(inputQueue.requestDidFinish())
    }

    private func sendHID(_ e: NSEvent) {
        if let hidEventSink { hidEventSink(e); return }
        switch e.type {
        case .flagsChanged: super.flagsChanged(with: e)
        case .keyUp: super.keyUp(with: e)
        default: super.keyDown(with: e)
        }
    }

    /// Focus leaves the view: release HID keys whose keyUp would otherwise be dropped with the queue.
    private func releaseHeldKeys() {
        let held = heldHIDKeys.values
        heldHIDKeys.removeAll()
        guard attachedRuntime != nil else { return }
        for e in held {
            guard let up = NSEvent.keyEvent(with: .keyUp, location: e.locationInWindow, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: e.windowNumber,
                                            context: nil, characters: e.characters ?? "",
                                            charactersIgnoringModifiers: e.charactersIgnoringModifiers ?? "",
                                            isARepeat: false, keyCode: e.keyCode) else { continue }
            sendHID(up)
        }
    }

    // MARK: composition

    /// Ends the composition without committing it (guest preedit cleared via `ime_reset`).
    func discardComposition() {
        guard hasMarkedText() else { return }
        clearMarkedState()
        textInputContext.discardMarkedText()
        sendIMEReset()
    }

    private func clearMarkedState() {
        markedText = NSMutableAttributedString()
        markedSelection = NSRange(location: 0, length: 0)
    }

    /// Clears the guest preedit of the composition that just ended (queued behind its earlier preedits/commits).
    private func sendIMEReset() {
        let generation = activeCompositionGeneration
        guard generation > 0, let rt = inputRuntime, rt.imeState.available else { return }
        runQueuedActions(inputQueue.enqueueReset(generation: generation))
    }

    /// Called by AccountRuntime on `ping.ime_bridge` / `ime_state` and when the guest goes away.
    func updateGuestIMEState(_ state: GuestIMEState) {
        let old = lastIMEState
        lastIMEState = state
        if hasMarkedText(), GuestIME.shouldCancelComposition(compositionGeneration: activeCompositionGeneration, newState: state) {
            clearMarkedState()
            textInputContext.discardMarkedText()
            // Same field turned password / inactive: clear its preedit. A new focus never gets the old field's
            // reset; guestd refuses the stale generation and drops that preedit itself.
            if state.generation == activeCompositionGeneration { sendIMEReset() }
        }
        if (old.x, old.y, old.width, old.height) != (state.x, state.y, state.width, state.height) {
            invalidateCaretCoordinates()
        }
    }

    /// Whether text from outside a keyDown (candidate clicked with the mouse, Emoji & Symbols panel, dictation) may
    /// go to the guest: only into an editable, non-password field with a known focus.
    private var imeTargetRuntime: AccountRuntime? {
        guard let rt = inputRuntime, GuestIME.shouldUseIMEForCurrentState(imeState: rt.imeState, hasMarkedText: false) else {
            return nil
        }
        return rt
    }


    // MARK: scrolling

    private var scroll = ScrollMapper()
    private var flushScheduled = false
    private var inputEpoch = UUID()
    /// Host-side GuestChannel failures (not an answer from guestd): never a reason to fall back for good.
    static func shouldDegradeScroll(for error: Error) -> Bool {
        guard let channelError = error as? GuestChannelError else { return true }
        return !channelError.isTransientScrollError
    }

    /// Precise deltas (trackpad, Magic Mouse, incl. the momentum phase) go to guestd's uinput hi-res
    /// wheel over vsock 1024 (`{"op":"scroll"}`); if that op is unavailable they are accumulated and
    /// replayed as whole wheel lines. Classic mouse wheels keep VZ's own handling.
    override func scrollWheel(with event: NSEvent) {
        guard let rt = inputRuntime else { return }
        guard event.hasPreciseScrollingDeltas else { super.scrollWheel(with: event); return }
        if event.phase == .began || event.phase == .mayBegin { scroll.reset() }
        scroll.add(scrollingDeltaX: Double(event.scrollingDeltaX), scrollingDeltaY: Double(event.scrollingDeltaY))
        if rt.guestScroll == .fallback || !rt.guest.isConnected {
            emitLines()
        } else if !flushScheduled {
            flushScheduled = true
            // Coalesce to ~120 Hz: one request per display frame at most.
            let epoch = inputEpoch
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 120) { [weak self] in
                self?.flushScroll(epoch: epoch)
            }
        }
    }

    private func flushScroll(epoch: UUID) {
        guard inputEpoch == epoch else { return }
        flushScheduled = false
        guard let rt = inputRuntime else { scroll.reset(); return }
        if rt.guestScroll == .fallback { emitLines(); return }
        while let (dx, dy) = scroll.takeUnits() {
            rt.guest.send(.scroll(dx: dx, dy: dy), timeout: 2) { [weak self, weak rt] r in
                guard let self, let rt, self.inputEpoch == epoch, self.inputRuntime === rt else { return }
                switch r {
                case .success: rt.guestScroll = .uinput
                case .failure(let e):
                    guard Self.shouldDegradeScroll(for: e) else { return }
                    if rt.guestScroll != .fallback { NSLog("cchouse: guest scroll unavailable, using wheel-line fallback") }
                    rt.guestScroll = .fallback
                    // Replay this batch so the first gesture on an older guestd isn't lost.
                    self.scroll.add(scrollingDeltaX: -Double(dx) * ScrollMapper.pointsPerDetent / ScrollMapper.unitsPerDetent,
                                     scrollingDeltaY: Double(dy) * ScrollMapper.pointsPerDetent / ScrollMapper.unitsPerDetent)
                    self.emitLines()
                }
            }
        }
    }

    /// Fallback: whole wheel lines as synthetic line-unit wheel events through VZ's own pointer path.
    private func emitLines() {
        guard inputRuntime != nil else { scroll.reset(); return }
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
        if event.isARepeat {
            // A repeat keeps its press's owner, decided in keyDown (also without a running VM): a guest-owned `1` held
            // while ⌘ joins stays the guest's, and a host-owned or orphan repeat never fires a menu item again.
            keyDown(with: event)
            return true
        }
        let key = event.charactersIgnoringModifiers ?? ""
        if Self.isHostShortcut(key: key, modifiers: event.modifierFlags, tabs: workspaceTabs) {
            if key == AppModel.Tab.application.keyEquivalent { return routeHostShortcut(event) }
            claimHostKey(event)
            return false // the main menu: Quit / Preferences / Hide / Minimize / 视图 tabs / 恢复环境
        }
        guard inputRuntime != nil else { return false }
        keyDown(with: event) // one path for every guest ⌘ key, whichever way AppKit delivered it
        return true
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { lastCapsLockOn = NSEvent.modifierFlags.contains(.capsLock) }
        if ok, let runtime = inputRuntime { AppModel.shared?.pushHostClipboard(to: runtime, beforePaste: nil) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        releaseHeldKeys()
        // Dropped first so the composition's reset is not stuck behind a request that will never be released.
        discardQueuedInput()
        discardComposition()
        pressedHIDKeyCodes.removeAll()
        return super.resignFirstResponder()
    }
}

extension GuestDisplayView: NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = Self.plainString(string)
        let wasMarked = hasMarkedText()
        clearMarkedState()
        guard !text.isEmpty else { return }
        guard !text.contains("\0") else {
            // guestd cannot take it as ime_commit: still end the guest preedit so both sides agree.
            if wasMarked { sendIMEReset() }
            return
        }
        if keyDownCommitted != nil {
            keyDownCommitted? += text
        } else if let rt = imeTargetRuntime {
            // Candidate clicked with the mouse, Emoji & Symbols panel, dictation.
            let generation = wasMarked ? activeCompositionGeneration : rt.imeState.generation
            runQueuedActions(inputQueue.enqueueCommit(text, generation: generation))
        } else if wasMarked {
            sendIMEReset()
        }
    }

    override func doCommand(by selector: Selector) {
        // Never super: NSResponder beeps for every unhandled Return / Delete. The key itself goes out as HID.
        keyDownDidCommand = true
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let attributed = (string as? NSAttributedString) ?? NSAttributedString(string: Self.plainString(string))
        let text = attributed.string
        let wasMarked = hasMarkedText()
        guard let rt = imeTargetRuntime else {
            // No editable guest field to compose in (also: mouse / Emoji panel / dictation into a password field).
            clearMarkedState()
            if !text.isEmpty || wasMarked { textInputContext.discardMarkedText() }
            return
        }
        guard !text.isEmpty else {
            clearMarkedState()
            if wasMarked {
                runQueuedActions(inputQueue.enqueuePreedit(text: "", cursorBegin: 0, cursorEnd: 0,
                                                           generation: activeCompositionGeneration))
            }
            return
        }
        guard !text.contains("\0"), text.utf8.count <= GuestProtocol.pasteMax else {
            // guestd/IBus cannot take this preedit: discard host and guest marked state so neither diverges.
            clearMarkedState()
            textInputContext.discardMarkedText()
            if wasMarked { sendIMEReset() }
            return
        }
        flushKeyDownCommit()
        if !wasMarked { activeCompositionGeneration = rt.imeState.generation }
        markedText = NSMutableAttributedString(attributedString: attributed)
        let length = (text as NSString).length
        let loc = selectedRange.location == NSNotFound ? length : min(selectedRange.location, length)
        markedSelection = NSRange(location: loc, length: min(selectedRange.length, length - loc))
        let (begin, end) = GuestIME.scalarOffsets(forUTF16Range: markedSelection, in: text)
        runQueuedActions(inputQueue.enqueuePreedit(text: text, cursorBegin: begin, cursorEnd: end,
                                                   generation: activeCompositionGeneration))
    }

    func unmarkText() {
        guard hasMarkedText() else { return }
        clearMarkedState()
        sendIMEReset()
    }

    func selectedRange() -> NSRange {
        hasMarkedText() ? markedSelection : NSRange(location: 0, length: 0)
    }

    func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: 0, length: markedText.length) : NSRange(location: NSNotFound, length: 0)
    }

    func hasMarkedText() -> Bool { markedText.length > 0 }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard hasMarkedText(), range.location != NSNotFound, range.location <= markedText.length else { return nil }
        let clamped = NSRange(location: range.location, length: min(range.length, markedText.length - range.location))
        actualRange?.pointee = clamped
        return markedText.attributedSubstring(from: clamped)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [.underlineStyle, .markedClauseSegment]
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        // Never hand NSNotFound back before a composition: the Emoji panel and candidate window then lose the caret.
        actualRange?.pointee = hasMarkedText() ? markedRange() : range
        let fallback = caretAnchor ?? NSRect(x: 16, y: bounds.height / 2, width: 2, height: 20)
        let st = runtime?.imeState ?? .inactive
        let caret = st.available ? GuestIME.viewCaretRect(fromGuestPixelRect: (x: st.x, y: st.y, width: st.width, height: st.height),
                                                          scale: window?.backingScaleFactor ?? 1, viewSize: bounds.size) : nil
        let local = caret ?? fallback
        guard let window else { return local }
        return window.convertToScreen(convert(local, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int { 0 }

    private func flushKeyDownCommit() {
        guard let pending = keyDownCommitted, !pending.isEmpty else { return }
        keyDownCommitted = ""
        keyDownDidFlushCommit = true
        guard keyDownGeneration > 0 else { return }
        runQueuedActions(inputQueue.enqueueCommit(pending, generation: keyDownGeneration))
    }

    private static func plainString(_ string: Any) -> String {
        if let s = string as? String { return s }
        if let a = string as? NSAttributedString { return a.string }
        return ""
    }
}

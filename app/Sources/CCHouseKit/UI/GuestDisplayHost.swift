import AppKit
import CCHCore

/// Per-account weak host stack coordinating which `GuestDisplayHost` currently owns `rt.displayView()`.
/// Never shared across accounts: each `AccountRuntime` owns its own instance.
@MainActor
final class GuestDisplayHostCoordinator {
    private final class WeakHost {
        weak var host: GuestDisplayHost?
        let id: UUID
        let registrationSequence: UInt64

        init(host: GuestDisplayHost, sequence: UInt64) {
            self.host = host
            self.id = host.hostID
            self.registrationSequence = sequence
        }
    }

    private var entries: [WeakHost] = []
    private var nextRegistrationSequence: UInt64 = 0
    private var nextMountGeneration: UInt64 = 0
    /// Host currently holding `rt.vmView`; guards late teardown/window-exit from clearing a newer host's input state.
    private(set) weak var currentHolder: GuestDisplayHost?

    /// Injectable scheduler for deferred focus requests so tests can observe and drive focus deterministically.
    var scheduleFocus: (@escaping @MainActor () -> Void) -> Void = { work in
        DispatchQueue.main.async { work() }
    }

    /// Whether `tab` is currently on the view branch that renders `GuestDisplayRepresentable` for `rt`.
    static func isDisplayBranchActive(for rt: AccountRuntime, tab: AppModel.Tab) -> Bool {
        let projection = rt.desktopAppProjection
        let isAppFocused: Bool
        if case .app = projection.focus {
            isAppFocused = true
        } else {
            isAppFocused = false
        }
        switch tab {
        case .browser:
            return rt.vmState != .stopped && !isAppFocused
        case .application:
            return rt.vmState == .running && projection.installed?.hasWindow == true && isAppFocused
        case .overview, .terminal:
            return false
        }
    }

    func register(_ host: GuestDisplayHost, runtime rt: AccountRuntime, model: AppModel? = nil) {
        pruneDeadEntries()
        if !entries.contains(where: { $0.id == host.hostID }) {
            nextRegistrationSequence &+= 1
            entries.append(WeakHost(host: host, sequence: nextRegistrationSequence))
        }
        if host.window != nil, host.mountGeneration == 0 {
            nextMountGeneration &+= 1
            host.mountGeneration = nextMountGeneration
        }
        reconcile(for: rt, model: model)
    }

    func hostDidMoveToWindow(_ host: GuestDisplayHost, runtime rt: AccountRuntime, model: AppModel? = nil) {
        pruneDeadEntries()
        guard entries.contains(where: { $0.id == host.hostID }) else {
            reconcile(for: rt, model: model)
            return
        }
        if host.window != nil {
            nextMountGeneration &+= 1
            host.mountGeneration = nextMountGeneration
        } else {
            host.mountGeneration = 0
        }
        reconcile(for: rt, model: model)
    }

    func unregister(_ host: GuestDisplayHost, runtime rt: AccountRuntime, model: AppModel? = nil) {
        host.mountGeneration = 0
        entries.removeAll { $0.host == nil || $0.id == host.hostID }
        reconcile(for: rt, model: model)
    }

    func reconcile(for rt: AccountRuntime, model: AppModel? = nil) {
        pruneDeadEntries()
        let resolvedModel = model ?? AppModel.shared
        let winner = selectWinner(for: rt, model: resolvedModel)

        guard let winner else {
            currentHolder = nil
            if let v = rt.vmView {
                if rt.lifecycleRefusal != nil {
                    v.setGuestMachine(nil)
                }
                if v.superview != nil {
                    v.invalidateShortcutRouting()
                    v.removeFromSuperview()
                }
            }
            return
        }

        let v = rt.displayView()
        let didReparent = v.superview !== winner
        if didReparent {
            if v.superview != nil {
                v.invalidateShortcutRouting()
                v.removeFromSuperview()
            }
            v.translatesAutoresizingMaskIntoConstraints = false
            winner.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: winner.leadingAnchor),
                v.trailingAnchor.constraint(equalTo: winner.trailingAnchor),
                v.topAnchor.constraint(equalTo: winner.topAnchor),
                v.bottomAnchor.constraint(equalTo: winner.bottomAnchor),
            ])
        }
        currentHolder = winner

        if didReparent {
            let expectedHostID = winner.hostID
            let expectedTab = winner.sourceTab
            let expectedMountGeneration = winner.mountGeneration
            let weakModel = resolvedModel
            scheduleFocus { [weak rt, weak winner, weak v, weak weakModel] in
                guard let rt, let winner, let v else { return }
                guard winner.hostID == expectedHostID,
                      winner.sourceTab == expectedTab,
                      winner.mountGeneration == expectedMountGeneration,
                      winner.runtime === rt,
                      v.superview === winner else { return }
                let activeModel = weakModel ?? AppModel.shared
                _ = activeModel?.focusWorkspaceViewIfAllowed(v, for: rt, targetTab: expectedTab)
            }
        }
    }

    private func selectWinner(for rt: AccountRuntime, model: AppModel?) -> GuestDisplayHost? {
        guard let model, model.selected === rt else { return nil }
        let visibleTab = model.visibleTab
        guard visibleTab == .browser || visibleTab == .application,
              Self.isDisplayBranchActive(for: rt, tab: visibleTab) else {
            return nil
        }

        var best: (host: GuestDisplayHost, mountGen: UInt64, regSeq: UInt64)?
        for entry in entries {
            guard let host = entry.host,
                  host.runtime === rt,
                  host.sourceTab == visibleTab,
                  host.window != nil else {
                continue
            }
            if host.mountGeneration == 0 {
                nextMountGeneration &+= 1
                host.mountGeneration = nextMountGeneration
            }
            let candidate = (host: host, mountGen: host.mountGeneration, regSeq: entry.registrationSequence)
            if let current = best {
                if candidate.mountGen > current.mountGen ||
                    (candidate.mountGen == current.mountGen && candidate.regSeq > current.regSeq) {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }
        return best?.host
    }

    private func pruneDeadEntries() {
        entries.removeAll { $0.host == nil }
    }

    #if DEBUG
    var registeredHostCountForTesting: Int {
        pruneDeadEntries()
        return entries.count
    }
    #endif
}

/// Container NSView owned by `GuestDisplayRepresentable`. Weakly holds `AccountRuntime` so `dismantleNSView`
/// and `viewDidMoveToWindow` can always clean up cleanly without retain cycles or cross-account leaks.
@MainActor
final class GuestDisplayHost: NSView {
    let hostID = UUID()
    private(set) weak var runtime: AccountRuntime?
    private(set) var sourceTab: AppModel.Tab
    fileprivate var mountGeneration: UInt64 = 0
    /// Optional model override for headless unit tests; defaults to `AppModel.shared`.
    weak var modelOverride: AppModel?

    var resolvedModel: AppModel? { modelOverride ?? AppModel.shared }

    init(runtime: AccountRuntime, sourceTab: AppModel.Tab, model: AppModel? = nil) {
        self.sourceTab = sourceTab
        self.modelOverride = model
        super.init(frame: .zero)
        bind(runtime: runtime, sourceTab: sourceTab)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func bind(runtime newRuntime: AccountRuntime, sourceTab newTab: AppModel.Tab) {
        let previousRuntime = runtime
        let runtimeChanged = previousRuntime !== newRuntime
        let tabChanged = sourceTab != newTab

        if runtimeChanged, let oldRuntime = previousRuntime {
            if let v = oldRuntime.vmView,
               v.superview === self,
               oldRuntime.displayHostCoordinator.currentHolder === self {
                v.invalidateShortcutRouting()
            }
            runtime = nil
            oldRuntime.displayHostCoordinator.unregister(self, runtime: oldRuntime, model: resolvedModel)
        }

        runtime = newRuntime
        sourceTab = newTab
        if runtimeChanged || tabChanged {
            mountGeneration = 0
        }
        newRuntime.displayHostCoordinator.register(self, runtime: newRuntime, model: resolvedModel)
    }

    func dismantle() {
        guard let oldRuntime = runtime else {
            mountGeneration = 0
            return
        }
        if let v = oldRuntime.vmView,
           v.superview === self,
           oldRuntime.displayHostCoordinator.currentHolder === self {
            v.invalidateShortcutRouting()
        }
        runtime = nil
        oldRuntime.displayHostCoordinator.unregister(self, runtime: oldRuntime, model: resolvedModel)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        // P1-A: only invalidate input state if this host is still the active holder of vmView.
        // A late-exiting old host must never wipe keys or IME composition on the newly mounted host.
        if newWindow == nil,
           let rt = runtime,
           let v = rt.vmView,
           v.superview === self,
           rt.displayHostCoordinator.currentHolder === self {
            v.invalidateShortcutRouting()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let rt = runtime else {
            mountGeneration = 0
            return
        }
        rt.displayHostCoordinator.hostDidMoveToWindow(self, runtime: rt, model: resolvedModel)
    }
}

import AppKit
import CCHCore
import Foundation

/// 「应用」 desktop app actions, guest focus, launch navigation and the overview row projection, behind
/// AppModel's facade. Per-account actions, capacity warnings and reinstall marks stay published on AppModel;
/// AccountDesktopApps keeps its lease and admission checks.
@MainActor
final class DesktopAppCoordinator {
    enum FocusSwitchError: Error {
        case timedOut
    }

    private unowned let model: AppModel
    private var desktopFocusRequest: DesktopFocusRequest?
    private var desktopFocusTask: Task<Void, Never>?
    private weak var desktopFocusRuntime: AccountRuntime?
    private var desktopLaunchNavigation: UUID?
    private var unsolicitedFocusGenerations: [ObjectIdentifier: UInt64] = [:]
    private var userGestureGeneration: UInt64 = 0
    /// An unsolicited focus event carries no host navigation ID. Until the next guest input or
    /// explicit Desktop launch, it cannot reverse an explicit tab or terminal link choice.
    /// Navigation intent alone never authorizes host clipboard delivery.
    private weak var userSelectedWorkspace: AccountRuntime?

    private(set) var browserFocusSwitchFailures: Set<AccountID> = [] {
        didSet {
            if oldValue != browserFocusSwitchFailures {
                model.objectWillChange.send()
            }
        }
    }

    /// Total time budget for a single workspace focus switch interaction (attempt 1 + optional backoff + attempt 2).
    /// Strictly bounded so two 10s RPCs can never stack serially.
    var focusSwitchTimeout: Duration = .seconds(10)
    /// Short backoff before the single transient retry when the target window is not yet mapped/focused.
    var focusSwitchRetryDelay: Duration = .milliseconds(500)
    /// Injectable sleep for deterministic tests.
    var focusSwitchSleep: (@MainActor (Duration) async throws -> Void)?

    init(model: AppModel) { self.model = model }

    deinit {
        desktopFocusRequest?.cancel()
        desktopFocusTask?.cancel()
    }

    /// What an app update relaunch would interrupt on the desktop app side, if anything.
    var activityDescription: String? {
        if model.extensionsCatalog.applications.removing { return "移除桌面应用" }
        if model.extensionsCatalog.applications.progress != nil { return "安装桌面应用" }
        for action in model.desktopActions.values {
            switch action.work {
            case .installing?: return "安装桌面应用"
            case .upgrading?: return "更新桌面应用"
            case .opening?, .exiting?, nil: break
            }
        }
        return nil
    }

    // MARK: guest focus & launch navigation

    var hasActiveFocusRequest: Bool { desktopFocusRequest != nil }

    func cancelFocusRequest() {
        desktopFocusRequest?.cancel()
        desktopFocusRequest = nil
        desktopFocusTask?.cancel()
        desktopFocusTask = nil
        desktopFocusRuntime = nil
        if model.visibleTab != .browser, let selected = model.selected {
            browserFocusSwitchFailures.remove(selected.id)
        }
    }

    func recordTabChoice(_ tab: AppModel.Tab, in rt: AccountRuntime) {
        userSelectedWorkspace = tab == .application || tab == .browser ? rt : nil
    }

    private func mayFollowGuest(_ rt: AccountRuntime) -> Bool {
        model.selected === rt && userSelectedWorkspace !== rt && model.canPresentGlobalSheet
            && model.hostHooks.isAppActive() && model.hostHooks.resolvedIsMainWindowKey()
            && rt.vmState == .running && rt.lifecycleRefusal == nil && !model.isQuitting
            && model.visibleTabs.contains(.application) && (model.tab == .browser || model.tab == .application)
    }

    func noteUserGesture(for rt: AccountRuntime) {
        if userSelectedWorkspace === rt { userSelectedWorkspace = nil }
        userGestureGeneration &+= 1
        if desktopFocusRuntime === rt {
            cancelFocusRequest()
        }
    }

    func hasBrowserFocusSwitchFailure(for rt: AccountRuntime) -> Bool {
        guard case .app = rt.desktopAppProjection.focus, rt.vmState != .stopped else { return false }
        return browserFocusSwitchFailures.contains(rt.id)
    }

    /// A user choice (tab, account) supersedes the tab switch a pending launch would make.
    func clearLaunchNavigation() {
        desktopLaunchNavigation = nil
    }

    /// The desktop app's own callbacks for `rt`: the legacy OAuth fallback, exit invalidation and guest focus.
    func wire(_ rt: AccountRuntime) {
        // Legacy fallback for un-restarted older `cch-guestd` instances that still emit `desktop_oauth`.
        // Newer guestd releases drive workspace switches solely through `desktop_focus`.
        rt.desktopApps.onOAuth = { [weak self, weak rt] stage in
            guard let self, let rt else { return }
            let model = self.model
            guard self.desktopFocusRequest == nil, self.mayFollowGuest(rt) else { return }
            if stage == .browserOpened { self.desktopLaunchNavigation = nil }
            model.clipboardOAuthCoordinator.programmaticFocus(rt)
            model.setTab(stage == .browserOpened ? .browser : .application, byUser: false, focusGuest: false)
        }
        rt.desktopApps.onExitInvalidated = { [weak model, weak rt] stillUnverified in
            guard let model, let rt else { return }
            let key = ObjectIdentifier(rt)
            guard let action = model.desktopActions[key], action.work == .exiting ||
                    action.failure == .exit || action.failure == .stopUnverified else { return }
            model.desktopActions[key] = stillUnverified ? .init(failure: .stopUnverified) : nil
        }
        rt.desktopApps.onFocus = { [weak self, weak rt] focus in
            guard let self, let rt else { return }
            self.handleUnsolicitedFocus(focus, in: rt)
        }
    }

    private func handleUnsolicitedFocus(_ focus: DesktopGuest.Focus, in rt: AccountRuntime) {
        unsolicitedFocusGenerations[ObjectIdentifier(rt), default: 0] &+= 1
        if case .app = focus {
            // Preserved below if an in-flight browser switch was superseded while app stays focused.
        } else {
            browserFocusSwitchFailures.remove(rt.id)
        }
        guard model.selected === rt else { return }
        if desktopFocusRequest != nil, desktopFocusRuntime === rt {
            // Unsolicited focus event arrived while our switch/retry is in flight:
            // suppress followDesktopFocus so the tab does not unexpectedly yank away,
            // cancel the superseded retry, and expose fallback if browser stays blocked by .app.
            cancelFocusRequest()
            if model.visibleTab == .browser, case .app = focus, rt.vmState != .stopped {
                browserFocusSwitchFailures.insert(rt.id)
            }
            return
        }
        followDesktopFocus(focus, in: rt)
    }

    private static func focusMatchesTarget(_ focus: DesktopGuest.Focus, target: AppModel.Tab,
                                           in rt: AccountRuntime) -> Bool {
        switch target {
        case .browser:
            return focus == .browser
        case .application:
            guard case .app(let instance) = focus else { return false }
            if let expected = rt.desktopAppProjection.installed?.instance {
                return instance == expected
            }
            return true
        case .overview, .terminal:
            return true
        }
    }

    private static func isTransientFocusError(_ error: Error, target: AppModel.Tab,
                                              in rt: AccountRuntime) -> Bool {
        guard let code = error as? DesktopGuest.Code else { return false }
        switch code {
        case .noWindow:
            if target == .browser { return true }
            return target == .application && rt.desktopAppProjection.installed?.hasWindow == true
        default:
            return false
        }
    }

    private static func seconds(from duration: Duration) -> TimeInterval {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    private func canContinueFocusSwitch(request: DesktopFocusRequest, rt: AccountRuntime, target: AppModel.Tab,
                                        expectedVM: UUID?, expectedFocusGen: UInt64,
                                        expectedUserGestureGen: UInt64) -> Bool {
        guard request.isCurrent, desktopFocusRequest === request, desktopFocusRuntime === rt else { return false }
        guard model.selected === rt,
              rt.vmState == .running,
              rt.readyVM == expectedVM,
              rt.guest.isConnected,
              rt.lifecycleRefusal == nil,
              rt.desktopAppProjection.guest != nil,
              model.visibleTab == target,
              model.sheet == nil,
              model.dialog == nil,
              unsolicitedFocusGenerations[ObjectIdentifier(rt), default: 0] == expectedFocusGen,
              userGestureGeneration == expectedUserGestureGen else {
            return false
        }
        return true
    }

    @MainActor
    private final class WeakBox<T: AnyObject> {
        weak var value: T?
        init(_ value: T) { self.value = value }
    }

    private static func runFocusAttempt(until deadline: ContinuousClock.Instant,
                                        attemptRequest: DesktopFocusRequest,
                                        sleep: @escaping @MainActor (Duration) async throws -> Void,
                                        operation: @escaping @MainActor (TimeInterval) async throws -> Void) async throws {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else {
            attemptRequest.cancel()
            throw FocusSwitchError.timedOut
        }
        let rpcTimeout = max(0.05, seconds(from: remaining))
        let work = Task { @MainActor in
            try await operation(rpcTimeout)
        }
        let timedOut = DesktopFocusRequest()
        let watchdog = Task { @MainActor in
            do {
                try await sleep(remaining)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            timedOut.cancel()
            attemptRequest.cancel()
            work.cancel()
        }
        defer {
            watchdog.cancel()
            attemptRequest.cancel()
            work.cancel()
        }
        try await withTaskCancellationHandler {
            do {
                try await work.value
            } catch is CancellationError {
                if !timedOut.isCurrent || ContinuousClock.now >= deadline {
                    throw FocusSwitchError.timedOut
                }
                throw CancellationError()
            }
        } onCancel: {
            watchdog.cancel()
            attemptRequest.cancel()
            work.cancel()
        }
    }

    func focusDesktopWorkspace(_ target: AppModel.Tab, in rt: AccountRuntime) {
        cancelFocusRequest()
        browserFocusSwitchFailures.remove(rt.id)
        guard target == .browser || target == .application else { return }

        // Cover early-exit branches (guest == nil, VM not running, or control channel disconnected):
        // if BrowserView is blocked behind focus == .app, stop spinning and surface the actionable fallback.
        let canIssueRPC = rt.vmState == .running
            && rt.desktopAppProjection.guest != nil
            && rt.guest.isConnected
            && model.selected === rt
            && model.visibleTab == target
            && model.sheet == nil
            && model.dialog == nil
            && rt.lifecycleRefusal == nil

        guard canIssueRPC else {
            if target == .browser,
               case .app = rt.desktopAppProjection.focus,
               rt.vmState != .stopped,
               model.selected === rt,
               model.visibleTab == .browser,
               rt.lifecycleRefusal == nil,
               model.sheet == nil,
               model.dialog == nil {
                browserFocusSwitchFailures.insert(rt.id)
            }
            return
        }

        let request = DesktopFocusRequest()
        let expectedVM = rt.readyVM
        let expectedFocusGen = unsolicitedFocusGenerations[ObjectIdentifier(rt), default: 0]
        let expectedUserGestureGen = userGestureGeneration
        let retryDelay = focusSwitchRetryDelay
        let deadline = ContinuousClock.now.advanced(by: focusSwitchTimeout)
        let sleep: @MainActor (Duration) async throws -> Void = focusSwitchSleep ?? { duration in
            try await Task.sleep(for: duration, clock: .continuous)
        }
        let modelBox = WeakBox(model)
        let rtBox = WeakBox(rt)

        desktopFocusRequest = request
        desktopFocusRuntime = rt

        let task = Task { @MainActor in
            defer {
                request.cancel()
                if let coordinator = modelBox.value?.desktopCoordinator,
                   coordinator.desktopFocusRequest === request {
                    coordinator.desktopFocusRequest = nil
                    coordinator.desktopFocusTask = nil
                    coordinator.desktopFocusRuntime = nil
                }
            }

            @MainActor func stillValid() -> Bool {
                guard let model = modelBox.value, let rt = rtBox.value else { return false }
                return model.desktopCoordinator.canContinueFocusSwitch(
                    request: request, rt: rt, target: target,
                    expectedVM: expectedVM, expectedFocusGen: expectedFocusGen,
                    expectedUserGestureGen: expectedUserGestureGen
                )
            }

            @MainActor func recordBrowserFallbackIfNeeded() {
                guard target == .browser,
                      let model = modelBox.value, let rt = rtBox.value,
                      request.isCurrent, model.desktopCoordinator.desktopFocusRequest === request,
                      model.selected === rt,
                      model.visibleTab == .browser,
                      rt.vmState != .stopped,
                      rt.readyVM == expectedVM,
                      rt.lifecycleRefusal == nil,
                      case .app = rt.desktopAppProjection.focus else { return }
                model.desktopCoordinator.browserFocusSwitchFailures.insert(rt.id)
            }

            enum AttemptOutcome {
                case done
                case retryAfterBackoff
            }

            for attempt in 0..<2 {
                guard stillValid() else { return }
                let attemptRequest = DesktopFocusRequest()
                let current: @Sendable () -> Bool = { request.isCurrent && attemptRequest.isCurrent }

                var attemptError: Error?
                do {
                    try await Self.runFocusAttempt(until: deadline, attemptRequest: attemptRequest, sleep: sleep) { timeout in
                        guard let rt = rtBox.value else { throw CancellationError() }
                        if target == .browser {
                            try await rt.desktopApps.activateBrowser(timeout: timeout, while: current)
                        } else {
                            try await rt.desktopApps.focusApp(timeout: timeout, while: current)
                        }
                    }
                } catch {
                    attemptError = error
                }

                let outcome: AttemptOutcome = {
                    guard let model = modelBox.value, let rt = rtBox.value else { return .done }
                    if !rt.guest.isConnected || rt.vmState != .running {
                        recordBrowserFallbackIfNeeded()
                        return .done
                    }
                    guard stillValid() else { return .done }

                    let confirmedFocus = rt.desktopApps.confirmedFocus
                    let projectedFocus = rt.desktopAppProjection.focus
                    if Self.focusMatchesTarget(confirmedFocus, target: target, in: rt)
                        && Self.focusMatchesTarget(projectedFocus, target: target, in: rt) {
                        model.desktopCoordinator.browserFocusSwitchFailures.remove(rt.id)
                        return .done
                    }

                    let canRetry: Bool
                    if attempt == 0 {
                        if let attemptError {
                            canRetry = Self.isTransientFocusError(attemptError, target: target, in: rt)
                        } else {
                            canRetry = target == .browser || rt.desktopAppProjection.installed?.hasWindow == true
                        }
                    } else {
                        canRetry = false
                    }

                    guard canRetry else {
                        recordBrowserFallbackIfNeeded()
                        return .done
                    }

                    let remainingBeforeSleep = ContinuousClock.now.duration(to: deadline)
                    guard remainingBeforeSleep > retryDelay else {
                        recordBrowserFallbackIfNeeded()
                        return .done
                    }
                    return .retryAfterBackoff
                }()

                guard outcome == .retryAfterBackoff else { return }

                do {
                    try await sleep(retryDelay)
                } catch {
                    return
                }

                let shouldContinue: Bool = {
                    guard stillValid(), let model = modelBox.value, let rt = rtBox.value else { return false }
                    if Self.focusMatchesTarget(rt.desktopAppProjection.focus, target: target, in: rt) {
                        model.desktopCoordinator.browserFocusSwitchFailures.remove(rt.id)
                        return false
                    }
                    if ContinuousClock.now >= deadline {
                        recordBrowserFallbackIfNeeded()
                        return false
                    }
                    return true
                }()
                guard shouldContinue else { return }
            }

            recordBrowserFallbackIfNeeded()
        }
        desktopFocusTask = task
    }

    private func followDesktopFocus(_ focus: DesktopGuest.Focus, in rt: AccountRuntime) {
        guard desktopFocusRequest == nil, mayFollowGuest(rt) else {
            if model.selected === rt, model.visibleTab == .browser, case .app = focus {
                browserFocusSwitchFailures.insert(rt.id)
            }
            return
        }
        let target: AppModel.Tab
        switch focus {
        case .browser: target = .browser
        case .app: target = .application
        case .none: return
        }
        guard target != model.tab else { return }
        if target == .browser { clearLaunchNavigation() }
        model.clipboardOAuthCoordinator.programmaticFocus(rt)
        model.setTab(target, byUser: false, focusGuest: false)
    }

    // MARK: desktop apps

    func desktopPresentation(for rt: AccountRuntime) -> AccountDesktopApps.Presentation {
        #if DEBUG
        if let fixture = model.desktopPreview, fixture.account == rt.id { return fixture.presentation }
        #endif
        return rt.desktopApps.presentation
    }

    private func desktopSelection(forDiskID diskID: String?) -> DesktopArtifactStore.Selection? {
        let catalog = model.store.desktopCatalog
        guard let index = catalog.index, Date() < index.expires, let disk = diskID,
              let selection = try? catalog.artifacts.selection(index: index, baseDiskID: disk, hostVersion: model.desktopHostVersion()),
              catalog.revocations?.contains(where: { $0.matches(id: selection.app.id, version: selection.app.version) }) == false
        else { return nil }
        return selection
    }

    private func desktopSelection(for rt: AccountRuntime) -> DesktopArtifactStore.Selection? {
        desktopSelection(forDiskID: rt.config.desktopDiskID)
    }

    /// Whether the overview「扩展」card should display the desktop app row for `rt`.
    /// Host-only cache without any account-level record or active operation stays hidden on overview,
    /// while `desktopRow(for:)` keeps projecting the full row for first-install flows from「扩展管理…」.
    func desktopRowVisible(for rt: AccountRuntime) -> Bool {
        let presentation = desktopPresentation(for: rt)
        let entry = rt.desktopAppProjection.guest?.entry
        let diskMismatch = presentation.diskMismatch
        let recordUnreadable = presentation.recordUnreadable || (!diskMismatch && entry?.install == .unknown)
        let key = ObjectIdentifier(rt)
        return presentation.installed != nil
            || presentation.knownActiveVersion != nil
            || presentation.pending != nil
            || (diskMismatch && presentation.grant?.previous.apps.isEmpty != true)
            || recordUnreadable
            || model.desktopActions[key] != nil
            || model.desktopCapacity[key] != nil
            || model.desktopReinstallAccounts.contains(rt.id)
    }

    func desktopRow(for rt: AccountRuntime) -> (name: String, spec: DesktopAppRowSpec)? {
        #if DEBUG
        if let fixture = model.desktopPreview, fixture.account == rt.id { return (DesktopAppUX.name, fixture.row) }
        #endif
        let catalog = model.store.desktopCatalog
        let cached = catalog.library?.entries.first
        let listed = catalog.index?.apps.first
        let presentation = desktopPresentation(for: rt)
        let projection = rt.desktopAppProjection
        let installed = presentation.installed
        let guest = projection.guest
        let entry = guest?.entry
        let diskMismatch = presentation.diskMismatch
        let recordUnreadable = presentation.recordUnreadable || (!diskMismatch && entry?.install == .unknown)
        guard cached != nil || installed != nil || presentation.knownActiveVersion != nil ||
              presentation.pending != nil || diskMismatch || recordUnreadable
        else { return nil }
        let selection = desktopSelection(for: rt)
        let active = presentation.knownActiveVersion != nil
        let accountKey = ObjectIdentifier(rt)
        let action = model.desktopActions[accountKey]
        let version = installed?.version ?? presentation.knownActiveVersion
        let update = version.flatMap(DebianVersion.init).flatMap { version in
            selection.flatMap { DebianVersion($0.app.version) }.map { version < $0 }
        } ?? false
        let pending = presentation.pending
        var facts = DesktopAppRowSpec.Facts()
        facts.reconnect = rt.desktopApps.handshakeFailed && rt.allowsDesktopControl &&
            rt.guest.isConnected && !presentation.legacy && !diskMismatch && rt.operation == nil
        facts.installed = installed != nil
        facts.knownActive = active
        facts.hasWindow = entry?.hasWindow == true
        facts.canExit = presentation.canExit
        facts.removing = cached?.state == .removing || pending == .uninstall
        facts.work = action?.work
        facts.progressText = action?.progressText
        facts.failure = action?.failure
        if facts.work == nil, facts.failure == nil, let space = model.desktopCapacity[accountKey] {
            facts.failure = .space(space.rowFailure)
        }
        if entry?.run == .stopping { facts.work = .exiting }
        if facts.work == nil, entry?.run == .starting { facts.work = .opening }
        if active, facts.failure == nil, entry?.code == .stopUnverified { facts.failure = .stopUnverified }
        if facts.failure == nil, entry?.run == .failed { facts.failure = active ? .exit : .open }
        if pending == .install || pending == .upgrade {
            let upgrading = pending == .upgrade
            let resuming = rt.operation?.kind == .desktopApps && projection.job?.kind == pending &&
                projection.job?.id == rt.desktopApps.pendingInstall?.jobID &&
                (projection.job?.state == .accepted || projection.job?.state == .running || projection.job?.state == .succeeded)
            if projection.job?.state == .failed || projection.job?.state == .unknown ||
                (entry?.install == .incomplete && !resuming) {
                if facts.failure == nil { facts.failure = upgrading ? .upgrade : .install }
            } else if presentation.hasControl {
                facts.work = upgrading ? .upgrading : .installing
            }
        }
        facts.libraryUnreadable = catalog.library == nil || catalog.revocations == nil
        let firstGrant = presentation.grant?.previous.apps.isEmpty == true
        facts.diskMismatch = diskMismatch && !firstGrant
        facts.canGrant = presentation.grant != nil
        facts.grantScheduled = rt.deferredDesktopGrant != nil
        if let entry, presentation.pending == nil, !diskMismatch {
            facts.installationIncomplete = entry.install == .incomplete
            facts.installationConflict = entry.install == .installed &&
                (entry.version != installed?.version || entry.manifest != installed?.digest)
        }
        facts.recordUnreadable = recordUnreadable
        facts.revoked = version.map { version in
            catalog.lastVerifiedRevocations.contains { $0.matches(id: DesktopGuest.appID, version: version) }
        } ?? false
        if rt.operation?.kind == .exportBackup { facts.operation = "正在导出备份" }
        else if rt.operation?.kind != .desktopApps { facts.operation = rt.lifecycleRefusal }
        if rt.vmState == .stopping { facts.operation = rt.powerControl.progressDetail }
        else if rt.vmState == .stopped, facts.operation == nil, !NodeWizard.needsBinding(rt),
                let refusal = rt.powerControl.startRefusal {
            facts.operation = refusal
        }
        let upgradeTarget = rt.systemUpgradeTarget
        let canAutoUpgrade = rt.canAutoUpgradeSystem
        let targetUpgradeSelection = canAutoUpgrade ? desktopSelection(forDiskID: upgradeTarget) : nil
        let oneClickUpgradeInstall = installed == nil && !active && canAutoUpgrade && targetUpgradeSelection != nil
        let baseBackgroundStatus: String? = {
            guard let manifest = model.baseSetup.manifest,
                  model.baseInfo?.diskID != manifest.diskID,
                  rt.config.desktopDiskID != manifest.diskID,
                  RuntimeFreshness.canAutoUpgrade(installed: model.baseInfo, to: manifest) else { return nil }
            switch model.baseSetup.backgroundPhase {
            case .downloading, .waitingForIdle, .provisioning, .retryScheduled:
                return DesktopAppUX.baseUpdating
            case .idle:
                return model.baseSetup.downloadPaused ? nil : DesktopAppUX.baseUpdating
            case .pausedInsufficientDiskSpace(let required, let available):
                return DesktopAppUX.baseUpdateInsufficientSpace(required: required, available: available)
            case .failed:
                return DesktopAppUX.baseUpdateFailed
            }
        }()
        let legacyStatus: String = {
            if canAutoUpgrade {
                return rt.vmState == .running ? DesktopAppUX.autoUpgradeRunning : DesktopAppUX.autoUpgradeStopped
            }
            switch rt.systemUpgradeSkip {
            case .modified:
                return DesktopAppUX.upgradeSkippedModified
            case .failed:
                return DesktopAppUX.upgradeSkippedFailed
            case nil:
                break
            }
            if let baseBackgroundStatus {
                return baseBackgroundStatus
            }
            return DesktopAppUX.legacy
        }()
        let unalignedLegacyDisk: Bool = {
            guard installed == nil, selection == nil, !active,
                  catalog.indexReadError != .expired,
                  let index = catalog.index, Date() < index.expires,
                  let app = index.apps.first, app.supports(hostVersion: model.desktopHostVersion()) else {
                return false
            }
            if let currentDisk = rt.config.desktopDiskID,
               app.variants.contains(where: { $0.baseDiskID == currentDisk }) {
                return false
            }
            if let target = upgradeTarget,
               canAutoUpgrade || rt.systemUpgradeSkip != nil,
               app.variants.contains(where: { $0.baseDiskID == target }),
               rt.config.desktopDiskID != target {
                return true
            }
            if baseBackgroundStatus != nil, let target = model.baseSetup.manifest?.diskID,
               app.variants.contains(where: { $0.baseDiskID == target }),
               rt.config.desktopDiskID != target {
                return true
            }
            if let disk = model.baseInfo?.diskID,
               app.variants.contains(where: { $0.baseDiskID == disk }),
               rt.config.desktopDiskID != disk {
                return true
            }
            return false
        }()
        let isLegacyEnvironment = guest?.session == .legacy || presentation.legacy ||
            (rt.vmState == .running && unalignedLegacyDisk)
        let vmNeedsMemoryUpgrade = rt.vmState == .running &&
            (projection.admission == .memoryRequired || rt.needsRestartForDesktopResources)
        let needsRestartForMode = rt.vmState == .running && rt.bootedMode == .offline && rt.mode != .offline
        let oneClickRestartableFirstInstall = installed == nil && !active && !isLegacyEnvironment && selection != nil &&
            (firstGrant || vmNeedsMemoryUpgrade || projection.admission == .restartRequired || needsRestartForMode)
        facts.restartRequired = projection.admission == .restartRequired &&
            !oneClickUpgradeInstall && !oneClickRestartableFirstInstall && !(installed == nil && isLegacyEnvironment)
        if vmNeedsMemoryUpgrade, installed != nil {
            facts.restartRequired = true
        }
        if needsRestartForMode, !oneClickUpgradeInstall, !oneClickRestartableFirstInstall {
            facts.restartRequired = true
        }
        if NodeWizard.needsBinding(rt) || rt.mode == .offline { facts.network = DesktopAppUX.binding }
        else if rt.desktopNetworkPaused { facts.network = AccountPhase.pausedDisconnected.label }
        else if rt.vmState == .running, !rt.desktopNetworkReady, !needsRestartForMode { facts.network = "正在连接…" }
        facts.upgradeModifiedPaths = rt.upgradeModifiedPaths
        if !oneClickUpgradeInstall {
            if isLegacyEnvironment { facts.environment = legacyStatus }
            else if guest?.session == .keyringUnavailable { facts.environment = DesktopAppUX.keyringUnavailable }
            else if guest?.resource == .unverified || guest?.session == .unverified || guest?.device == .unverified {
                facts.environment = "应用暂不可用"
            } else if guest?.resource == .insufficientMemory, !vmNeedsMemoryUpgrade { facts.memoryRequired = true }
        }
        if rt.isUpgrading, rt.canAutoUpgradeSystem, action?.work == nil {
            facts.waiting = "正在更新系统组件…"
        } else if !oneClickUpgradeInstall, !oneClickRestartableFirstInstall {
            if rt.vmState == .running, !presentation.hasControl { facts.waiting = "正在连接…" }
            else if (rt.vmState == .starting || (rt.vmState == .running && projection.admission == .unavailable)),
                    action?.work == nil { facts.waiting = "正在准备…" }
        } else if rt.vmState == .starting, action?.work == nil {
            facts.waiting = "正在准备…"
        }
        if selection == nil, !active, !oneClickUpgradeInstall {
            if catalog.refreshing, installed == nil {
                facts.recheckingCatalog = true
            } else if catalog.indexReadError == .expired || catalog.index.map({ Date() >= $0.expires }) == true {
                facts.authorization = "应用列表已过期"
            } else if catalog.index == nil { facts.authorization = "暂时无法验证应用列表" }
            else if catalog.index?.apps.isEmpty == true { facts.authorization = "已下架" }
            else if installed == nil, let app = catalog.index?.apps.first {
                if !app.supports(hostVersion: model.desktopHostVersion()) {
                    facts.authorization = ExtensionsSheetSpec.updateRequired
                } else if unalignedLegacyDisk {
                    facts.authorization = legacyStatus
                } else {
                    facts.authorization = DesktopAppUX.unsupported
                }
            }
        }
        facts.upgradeInstall = oneClickUpgradeInstall
        facts.update = update
        facts.stopped = rt.vmState == .stopped
        facts.reinstall = model.desktopReinstallAccounts.contains(rt.id)
        return (cached?.name ?? listed?.name ?? DesktopAppUX.name, .derive(facts))
    }

    func recheckDesktopCatalog(for rt: AccountRuntime) {
        guard !model.isQuitting else { return }
        var targets = Set(model.extensionsCatalog.applications.accountDiskIDs)
        if let disk = rt.config.desktopDiskID { targets.insert(disk) }
        if let upgradeDisk = rt.systemUpgradeTarget { targets.insert(upgradeDisk) }
        _ = model.extensionsCatalog.applications.scheduleBackgroundRefresh(forDiskIDs: targets, force: true)
    }

    func retryAccountUpgrade(for rt: AccountRuntime) {
        guard !model.isQuitting, model.runtime(rt.id) === rt else { return }
        if model.selected === rt, model.sheet == nil, model.dialog == nil,
           let prompt = desktopOpenPrompt(for: rt, clearsUpgradeSkip: true) {
            model.dialog = .desktopOpen(prompt)
            return
        }
        rt.clearUpgradeSkipForRetry()
        if rt.vmState == .running {
            model.restart(rt)
        } else if rt.vmState == .stopped {
            model.powerToggle(rt)
        }
    }

    func revealUpgradeLog(for rt: AccountRuntime) {
        let logFile = rt.paths.logsDir(rt.id).appendingPathComponent("upgrade.log")
        if FileManager.default.fileExists(atPath: logFile.path) {
            NSWorkspace.shared.activateFileViewerSelecting([logFile])
        } else if FileManager.default.fileExists(atPath: rt.paths.logsDir(rt.id).path) {
            NSWorkspace.shared.open(rt.paths.logsDir(rt.id))
        } else {
            model.exportDiagnostics()
        }
    }

    struct DesktopFirstInstallTarget {
        let name: String
        let selection: DesktopArtifactStore.Selection
        let needsSystemUpgrade: Bool
    }

    /// Read-only precondition check shared by `requestDesktopOpen` and `DesktopExtensionsCatalog.handoffFirstInstall`.
    /// Does not check `sheet == nil` so the extensions sheet can validate before closing itself.
    func desktopFirstInstallTarget(for rt: AccountRuntime) -> DesktopFirstInstallTarget? {
        guard model.selected === rt, model.dialog == nil, !model.isQuitting else { return nil }
        return currentFirstInstallTarget(for: rt)
    }

    private func currentFirstInstallTarget(for rt: AccountRuntime) -> DesktopFirstInstallTarget? {
        guard let row = desktopRow(for: rt), row.spec.open == .firstInstall else { return nil }
        if rt.vmState != .running {
            guard rt.vmState == .stopped, rt.powerControl.startRefusal == nil else { return nil }
        }
        let needsSystemUpgrade = rt.canAutoUpgradeSystem && desktopSelection(for: rt) == nil
        let selection = needsSystemUpgrade
            ? desktopSelection(forDiskID: rt.systemUpgradeTarget)
            : desktopSelection(for: rt)
        guard let selection else { return nil }
        return DesktopFirstInstallTarget(name: row.name, selection: selection, needsSystemUpgrade: needsSystemUpgrade)
    }

    func availableUpdate(for rt: AccountRuntime) -> DesktopOpenPrompt? {
        guard model.selected === rt, model.runtime(rt.id) === rt, model.dialog == nil, !model.isQuitting,
              rt.vmState == .running || (rt.vmState == .stopped && rt.powerControl.startRefusal == nil),
              desktopRow(for: rt)?.spec.canUpdate == true else { return nil }
        return desktopOpenPrompt(for: rt)
    }

    func requestDesktopUpdate(_ rt: AccountRuntime) {
        guard model.sheet == nil, let prompt = availableUpdate(for: rt) else { return }
        model.dialog = .desktopOpen(prompt)
    }

    func requestDesktopOpen(_ rt: AccountRuntime) {
        guard model.selected === rt, model.sheet == nil, model.dialog == nil, !model.isQuitting,
              let row = desktopRow(for: rt) else { return }
        if rt.vmState != .running {
            guard rt.vmState == .stopped, rt.powerControl.startRefusal == nil else { return }
        }
        switch row.spec.open {
        case .disabled, .progress: break
        case .reconnect:
            let key = ObjectIdentifier(rt)
            if model.desktopActions[key]?.work == .opening { model.desktopActions[key] = nil }
            rt.desktopApps.retryHandshake()
        case .current: openDesktop(rt, replacing: nil)
        case .firstInstall, .chooseUpdate:
            guard let prompt = desktopOpenPrompt(for: rt) else { return }
            model.dialog = .desktopOpen(prompt)
        }
    }

    /// The confirmation that the current state calls for, whether or not an alert is still open.
    private func desktopOpenPrompt(for rt: AccountRuntime, clearsUpgradeSkip: Bool = false) -> DesktopOpenPrompt? {
        func firstInstall(_ target: DesktopFirstInstallTarget, currentVersion: String?, allowCurrent: Bool) -> DesktopOpenPrompt {
            let grant = rt.desktopApps.presentation.grant
            let needsRestartForOther = rt.vmState == .running &&
                (grant != nil || rt.desktopAppProjection.admission == .restartRequired ||
                 (rt.bootedMode == .offline && rt.mode != .offline))
            return .init(runtime: rt, name: target.name, selection: target.selection,
                         kind: .firstInstall, currentVersion: currentVersion, allowCurrent: allowCurrent,
                         needsRestartForMemory: rt.needsRestartForDesktopResources,
                         needsSystemUpgrade: target.needsSystemUpgrade,
                         needsRestartForOther: needsRestartForOther,
                         clearsUpgradeSkip: clearsUpgradeSkip,
                         sourceVM: rt.vmState == .running ? rt.readyVM : nil,
                         grant: grant)
        }
        let version = desktopPresentation(for: rt).installed?.version
        if clearsUpgradeSkip {
            guard rt.isUpgradeEligibleIgnoringSkip, version == nil,
                  !NodeWizard.needsBinding(rt), rt.mode != .offline, rt.lifecycleRefusal == nil,
                  rt.vmState == .running || (rt.vmState == .stopped && rt.powerControl.startRefusal == nil),
                  let selection = desktopSelection(forDiskID: rt.systemUpgradeTarget) else { return nil }
            return firstInstall(.init(name: desktopRow(for: rt)?.name ?? DesktopAppUX.name, selection: selection,
                                      needsSystemUpgrade: true), currentVersion: nil, allowCurrent: false)
        }
        let allowCurrent = version.map { version in
            model.store.desktopCatalog.revocations?.contains { $0.matches(id: DesktopGuest.appID, version: version) } == false
        } ?? false
        if let target = currentFirstInstallTarget(for: rt) {
            return firstInstall(target, currentVersion: version, allowCurrent: allowCurrent)
        }
        guard let row = desktopRow(for: rt), row.spec.open == .chooseUpdate || row.spec.canUpdate,
              let selection = desktopSelection(for: rt) else { return nil }
        return .init(runtime: rt, name: row.name, selection: selection,
                     kind: .chooseUpdate, currentVersion: version, allowCurrent: allowCurrent && !row.spec.canUpdate,
                     sourceVM: rt.vmState == .running ? rt.readyVM : nil)
    }

    /// `cch` can start, stop or restart the environment while the alert is open. Returns false when the
    /// alert no longer describes what would happen: the current one replaces it, or a toast says what to do.
    private func stillDescribesCurrentState(_ prompt: DesktopOpenPrompt) -> Bool {
        let rt = prompt.runtime
        if rt.vmState == .running || rt.vmState == .stopped {
            guard prompt.sourceVM != (rt.vmState == .running ? rt.readyVM : nil) else { return true }
            if let current = desktopOpenPrompt(for: rt, clearsUpgradeSkip: prompt.clearsUpgradeSkip) {
                guard current.needsRestart || prompt.needsRestart || current.message != prompt.message ||
                        current.title != prompt.title || current.grant != prompt.grant else { return true }
                model.presentFollowUpDialog(.desktopOpen(current), for: rt)
                return false
            }
        }
        explainBlockedInstall(prompt)
        return false
    }

    private func explainBlockedInstall(_ prompt: DesktopOpenPrompt) {
        let rt = prompt.runtime
        let message: String
        if rt.vmState == .starting || rt.vmState == .stopping {
            message = "环境状态已变化，请等启动或关机完成后重试"
        } else if let row = desktopRow(for: rt)?.spec, row.open == .disabled {
            let reason = (rt.vmState == .stopped ? rt.powerControl.startRefusal : nil) ?? row.text
            let action = prompt.kind == .chooseUpdate ? "更新" : "安装"
            message = "暂时不能\(action)：\(reason.trimmingCharacters(in: ["…", "。"]))。请处理后重试"
        } else {
            message = "环境状态已变化，请重试"
        }
        model.showToast(message, duration: 5)
    }

    func acceptDesktopOpen(_ prompt: DesktopOpenPrompt, install: Bool) {
        let rt = prompt.runtime
        if install, model.selected === rt, model.sheet == nil, !model.isQuitting, model.runtime(rt.id) === rt {
            guard stillDescribesCurrentState(prompt) else { return }
        }
        let row = desktopRow(for: rt)
        let rowMatches = prompt.clearsUpgradeSkip ? row?.spec.remedy == .retryUpgrade :
            (row?.spec.open == prompt.kind || (prompt.kind == .chooseUpdate && row?.spec.canUpdate == true && !prompt.allowCurrent))
        guard model.selected === rt, model.sheet == nil, !model.isQuitting else { return }
        guard rt.vmState == .running || (rt.vmState == .stopped && rt.powerControl.startRefusal == nil),
              desktopPresentation(for: rt).installed?.version == prompt.currentVersion,
              prompt.grant == rt.desktopApps.presentation.grant, rowMatches else {
            if install { explainBlockedInstall(prompt) }
            return
        }
        if install {
            if prompt.needsSystemUpgrade {
                let upgradeEligible = prompt.clearsUpgradeSkip ? rt.isUpgradeEligibleIgnoringSkip : rt.canAutoUpgradeSystem
                guard upgradeEligible,
                      desktopSelection(forDiskID: rt.systemUpgradeTarget) == prompt.selection else {
                    model.showToast("应用列表已更新")
                    return
                }
            } else {
                guard desktopSelection(for: rt) == prompt.selection else { model.showToast("应用列表已更新"); return }
            }
            if prompt.clearsUpgradeSkip {
                rt.clearUpgradeSkipForRetry()
            }
            openDesktop(rt, replacing: prompt.selection, restartForDesktop: prompt.needsRestart,
                        expectSystemUpgrade: prompt.needsSystemUpgrade, grant: prompt.grant)
        } else {
            guard prompt.allowCurrent, let version = desktopPresentation(for: rt).installed?.version,
                  model.store.desktopCatalog.revocations?.contains(where: { $0.matches(id: DesktopGuest.appID, version: version) }) == false
            else { return }
            openDesktop(rt, replacing: nil)
        }
    }

    private struct KeyringTimeout: Error {}

    func waitForDesktopOpen(_ rt: AccountRuntime, vm: UUID, action: UUID, until deadline: ContinuousClock.Instant,
                            resuming pendingInstall: DesktopAppRegistration.Pending? = nil,
                            sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async -> Void) async throws {
        let key = ObjectIdentifier(rt)
        let opening = model.desktopActions[key]?.work == .opening
        func deadlineError() -> Error {
            if opening, rt.desktopAppProjection.guest?.session == .keyringUnavailable { return KeyringTimeout() }
            return DesktopGuest.Code.notAllowed
        }
        func ready() throws -> Bool {
            try Task.checkCancellation()
            guard model.runtime(rt.id) === rt, rt.readyVM == vm, rt.allowsDesktopControl,
                  model.desktopActions[key]?.id == action, !rt.desktopApps.handshakeFailed,
                  rt.lifecycleRefusal(for: rt.desktopApps.recoveryOwner(for: pendingInstall, operation: rt.operation)) == nil
            else { throw DesktopGuest.Code.notAllowed }
            guard ContinuousClock.now < deadline else { throw deadlineError() }
            if pendingInstall != nil, rt.desktopApps.hasControl { return true }
            let projection = rt.desktopAppProjection
            switch projection.admission {
            case .available, .revoked, .memoryRequired, .restartRequired: return true
            default:
                // During boot the guest can report an unavailable keyring before its probe finishes.
                return rt.desktopApps.legacy
            }
        }

        // No suspension between the first check and subscription on MainActor. Only
        // re-read state in the consumer, after @Published setters have committed.
        if try ready() { return }
        let (signals, listener) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var expired: Error?
        var invalidated = false
        func invalidate() {
            // finish() alone cannot withdraw a wake already delivered to the consumer.
            invalidated = true
            listener.finish()
        }
        let subscriptions = [
            rt.$desktopAppProjection.removeDuplicates {
                $0.admission == $1.admission && $0.guest?.session == $1.guest?.session
            }.dropFirst().sink { _ in listener.yield() },
            // confirmGuestPing also sets guestBuild when only capabilities change.
            rt.$guestBuild.dropFirst().sink { _ in listener.yield() },
            rt.$vmState.sink { if $0 != .running { invalidate() } },
            rt.$operation.sink { permit in
                if rt.desktopApps.recoveryOwner(for: pendingInstall, operation: permit) != nil { listener.yield() }
                else if permit != nil { invalidate() }
            },
            model.$desktopActions.sink { if $0[key]?.id != action { invalidate() } },
            model.$runtimes.sink { if !$0.contains(where: { $0 === rt }) { invalidate() } },
            // Handshake failure sends a manual notification from didSet.
            rt.objectWillChange.sink { _ in
                if rt.desktopApps.handshakeFailed || !rt.allowsDesktopControl { invalidate() }
            }
        ]
        let timer = Task {
            await sleepUntil(deadline)
            guard !Task.isCancelled, !invalidated else { return }
            expired = deadlineError()
            invalidate()
        }
        defer {
            timer.cancel()
            subscriptions.forEach { $0.cancel() }
            listener.finish()
        }
        for await _ in signals {
            if invalidated { break }
            if try ready() { return }
        }
        try Task.checkCancellation()
        throw expired ?? DesktopGuest.Code.notAllowed
    }

    func openDesktop(_ rt: AccountRuntime, replacing selection: DesktopArtifactStore.Selection?,
                     restartForDesktop: Bool = false,
                     expectSystemUpgrade: Bool = false,
                     grant: DesktopAppRegistration.Grant? = nil,
                     lowSpaceConfirmed: Bool = false,
                     sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async -> Void = {
                         try? await Task.sleep(until: $0, clock: .continuous)
                     }) {
        // A cold Open can race the handshake's upgrade reconciliation. Capture the
        // target for comparison only. Open never authorizes a new installation.
        let pending = expectSystemUpgrade ? nil : rt.desktopApps.pendingInstall
        let openingUpgrade = selection == nil && rt.vmState == .stopped && pending?.kind == .upgrade
        let pendingInstall = selection != nil || openingUpgrade ? pending : nil
        let recoveryTarget = openingUpgrade ? desktopSelection(for: rt) : selection
        let recoveryOwner = rt.desktopApps.recoveryOwner(for: pendingInstall, operation: rt.operation)
        guard model.runtime(rt.id) === rt, rt.lifecycleRefusal(for: recoveryOwner) == nil,
              rt.vmState == .running || rt.vmState == .stopped else { return }
        let key = ObjectIdentifier(rt)
        guard model.desktopActions[key]?.work == nil else { return }
        let wasInstalled = desktopPresentation(for: rt).installed != nil
        let willInstall = selection != nil || expectSystemUpgrade
        if !lowSpaceConfirmed, rt.vmState == .stopped || restartForDesktop {
            let level = model.refreshHostDiskSpace()
            if willInstall || restartForDesktop {
                // Do not stop a running environment for work that already cannot fit.
                let minimum = expectSystemUpgrade ? HostDiskSpaceGuard.warningEnterBytes : DesktopArtifactStore.minimumHostBytes
                if let free = rt.store.availableBytes(rt.paths.disk(rt.id)) ?? rt.store.availableBytes(rt.paths.accountsDir),
                   free < minimum {
                    model.desktopCapacity[key] = .macSpace(requiredBytes: minimum, target: .accountDisk)
                    return
                }
            } else if case .critical(let bytes) = level {
                model.presentFollowUpDialog(.lowDiskSpaceStart(rt, bytes, .desktop), for: rt)
                return
            }
        }
        if willInstall, model.store.desktopCatalog.hasActiveDesktopInstall(excludingPendingFor: rt) ||
            model.desktopActions.values.contains(where: { $0.work == .installing || $0.work == .upgrading }) {
            model.showToast("另一项桌面应用安装或更新正在进行，请稍后重试")
            return
        }
        let navigation = UUID()
        if model.selected === rt {
            // An explicit Open supersedes a previous tab click, including an unfinished focus request.
            // Clear it here, never when the asynchronous open finishes over a newer user selection.
            cancelFocusRequest()
            userSelectedWorkspace = nil
        }
        desktopLaunchNavigation = navigation
        let initialWork: DesktopAppRowSpec.Work = willInstall ? (wasInstalled ? .upgrading : .installing) : .opening
        let initialProgress: String? = if expectSystemUpgrade { "正在更新系统组件…" }
            else if restartForDesktop { "正在重启环境…" }
            else if willInstall && rt.vmState == .stopped { "正在启动环境…" }
            else if !willInstall { DesktopAppUX.opening }
            else { nil }
        let needsStartOrRestart = restartForDesktop || rt.vmState == .stopped
        let action = DesktopAppAction(work: initialWork, progressText: initialProgress, awaitingRestart: needsStartOrRestart)
        model.desktopActions[key] = action
        // Cancel even if the user switches back before the waiting task resumes.
        let selectionChange = willInstall ? nil : model.$selectedID
            .first { [id = rt.id] in $0 != id }
            .sink { [weak model] _ in
                guard model?.desktopActions[key]?.id == action.id else { return }
                model?.desktopActions[key] = nil
            }
        Task { [weak self, weak rt] in
            defer { selectionChange?.cancel() }
            guard let self, let rt else { return }
            let model = self.model
            guard model.runtime(rt.id) === rt, model.desktopActions[key]?.id == action.id else { return }
            var packageFailure: DesktopAppRowSpec.Failure? = willInstall ? (wasInstalled ? .upgrade : .install) : nil
            do {
                if grant != nil, !restartForDesktop, rt.vmState != .stopped { throw DesktopAppError.busy }
                if restartForDesktop {
                    guard rt.vmState == .running, let originalVM = rt.readyVM else {
                        throw DesktopGuest.Code.notAllowed
                    }
                    let originalDisk = try? DesktopDiskIdentity(disk: rt.paths.disk(rt.id))
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        let label = expectSystemUpgrade ? "正在更新系统组件…" : "正在重启 \(rt.config.displayName)…"
                        var resumed = false
                        func finish(_ result: Result<Void, Error>) {
                            guard !resumed else { return }
                            resumed = true
                            continuation.resume(with: result)
                        }
                        let accepted = rt.runStoppedOperation(.restart, onFailure: { error in
                            finish(.failure(error))
                        }) { [weak model, weak rt] _ in
                            guard let model, let rt else { finish(.failure(CancellationError())); return }
                            guard !model.isQuitting, model.runtime(rt.id) === rt,
                                  model.desktopActions[key]?.id == action.id else {
                                finish(.failure(CancellationError()))
                                return
                            }
                            if let originalDisk, (try? DesktopDiskIdentity(disk: rt.paths.disk(rt.id))) != originalDisk {
                                finish(.failure(DesktopAppError.corruptState))
                                return
                            }
                            if let grant { try rt.authorizeDesktop(grant) }
                            rt.start(bootText: label, bootPurpose: .desktopApp) { result in
                                finish(result)
                            }
                        }
                        if !accepted {
                            finish(.failure(DesktopAppError.busy))
                        } else if rt.operation?.kind == .restart, rt.vmState == .stopping {
                            rt.bootText = label
                        }
                    }
                    if model.desktopActions[key]?.id == action.id {
                        model.desktopActions[key]?.awaitingRestart = false
                    }
                    guard !Task.isCancelled, !model.isQuitting, model.runtime(rt.id) === rt,
                          model.desktopActions[key]?.id == action.id,
                          let restartedVM = rt.readyVM, restartedVM != originalVM
                    else { throw DesktopGuest.Code.notAllowed }
                } else if rt.vmState == .stopped {
                    if let grant { try rt.authorizeDesktop(grant) }
                    let bootLabel = expectSystemUpgrade ? "正在更新系统组件…" : nil
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        rt.start(bootText: bootLabel, bootPurpose: .desktopApp, lowSpaceConfirmed: lowSpaceConfirmed) {
                            continuation.resume(with: $0)
                        }
                    }
                    if model.desktopActions[key]?.id == action.id {
                        model.desktopActions[key]?.awaitingRestart = false
                    }
                }
                if expectSystemUpgrade {
                    if rt.systemUpgradeSkip != nil {
                        if model.desktopActions[key]?.id == action.id { model.desktopActions[key] = nil }
                        return
                    }
                    if rt.systemUpgradeTarget != nil {
                        throw DesktopAppError.unavailable
                    }
                }
                guard let vm = rt.readyVM else { throw DesktopGuest.Code.notAllowed }
                if willInstall, model.desktopActions[key]?.id == action.id {
                    model.desktopActions[key]?.progressText = "正在准备安装环境…"
                }
                @MainActor func prepareToOpen() {
                    packageFailure = nil
                    model.desktopCapacity[key] = nil
                    model.desktopReinstallAccounts.remove(rt.id)
                    model.desktopActions[key]?.work = .opening
                    model.desktopActions[key]?.progressText = DesktopAppUX.opening
                }
                var needsInstall = willInstall
                if let pendingInstall {
                    // The startup deadline covers control readiness, not package recovery.
                    try await waitForDesktopOpen(rt, vm: vm, action: action.id, until: .now.advanced(by: .seconds(20)),
                                                 resuming: pendingInstall, sleepUntil: sleepUntil)
                    model.desktopActions[key]?.progressText = nil
                    guard let recoveryTarget else { throw DesktopAppError.unavailable }
                    let recovery = try await rt.desktopApps.resumeInstall(
                        pendingInstall, target: recoveryTarget, reconcileIfIdle: !openingUpgrade
                    )
                    guard model.desktopActions[key]?.id == action.id, rt.readyVM == vm else { return }
                    if openingUpgrade {
                        guard recovery == .atTarget, rt.config.desktopDiskID == recoveryTarget.variant.baseDiskID else {
                            throw DesktopAppError.packageFailed
                        }
                    } else if recovery == .atTarget {
                        // Opening an installed app checks revocations, not the index used for a new install.
                        needsInstall = false
                        prepareToOpen()
                    }
                }
                let deadline = ContinuousClock.now.advanced(by: .seconds(20))
                try await waitForDesktopOpen(rt, vm: vm, action: action.id, until: deadline, sleepUntil: sleepUntil)
                selectionChange?.cancel()
                guard !Task.isCancelled, model.runtime(rt.id) === rt, rt.readyVM == vm,
                      model.desktopActions[key]?.id == action.id, rt.desktopApps.hasControl,
                      !rt.desktopApps.handshakeFailed, rt.lifecycleRefusal == nil,
                      ContinuousClock.now < deadline
                else { throw DesktopGuest.Code.notAllowed }
                if needsInstall {
                    model.desktopActions[key]?.work = wasInstalled ? .upgrading : .installing
                    model.desktopActions[key]?.progressText = "正在检查版本…"
                    await model.store.desktopCatalog.refreshBeforeOpen(forDiskID: rt.config.desktopDiskID)
                    guard !Task.isCancelled, model.desktopActions[key]?.id == action.id, rt.readyVM == vm else { return }
                    let resolvedSelection = desktopSelection(for: rt)
                    guard let installSelection = resolvedSelection else {
                        if model.store.desktopCatalog.indexReadError == .expired ||
                            model.store.desktopCatalog.index.map({ Date() >= $0.expires }) == true {
                            throw DesktopAppError.expired
                        }
                        throw DesktopAppError.unavailable
                    }
                    if !expectSystemUpgrade, let expected = selection, wasInstalled || pendingInstall != nil, installSelection != expected {
                        throw DesktopAppError.authorizationChanged
                    }
                    model.desktopActions[key]?.progressText = "正在下载…"
                    try await rt.desktopApps.install(installSelection, onProgress: { [weak model] progress in
                        guard let model, let current = model.desktopActions[key],
                              current.id == action.id,
                              current.work == .installing || current.work == .upgrading else { return }
                        model.desktopActions[key]?.progressText = DesktopAppUX.downloadProgressText(progress)
                    }, onInstalling: { [weak model] in
                        guard let model, model.desktopActions[key]?.id == action.id else { return }
                        model.desktopActions[key]?.progressText = nil
                    })
                    guard model.desktopActions[key]?.id == action.id, rt.readyVM == vm else { return }
                    prepareToOpen()
                }
                model.desktopActions[key]?.progressText = nil
                if rt.desktopAppProjection.installed?.hasWindow == true {
                    do { try await rt.desktopApps.activateApp() }
                    catch DesktopGuest.Code.noWindow {
                        guard model.desktopActions[key]?.id == action.id, rt.readyVM == vm else { return }
                        try await rt.desktopApps.open()
                    }
                } else { try await rt.desktopApps.open() }
                guard model.desktopActions[key]?.id == action.id, rt.readyVM == vm else { return }
                model.desktopActions[key] = nil
                if model.selected === rt, desktopLaunchNavigation == navigation,
                   model.visibleTabs.contains(.application) {
                    if !model.hostHooks.isAppActive() || !model.hostHooks.resolvedIsMainWindowKey() {
                        model.clipboardOAuthCoordinator.programmaticFocus(rt)
                    }
                    model.setTab(.application, byUser: false, focusGuest: false)
                }
            } catch {
                guard model.desktopActions[key]?.id == action.id else { return }
                model.desktopActions[key]?.awaitingRestart = false
                if expectSystemUpgrade, rt.systemUpgradeSkip != nil {
                    model.desktopActions[key] = nil
                    return
                }
                if error is CancellationError {
                    model.desktopActions[key] = nil
                    return
                }
                if let resourceError = error as? VMResourceError {
                    model.desktopActions[key] = nil
                    model.dialog = .error("启动失败：\(resourceError)")
                    return
                }
                if rt.desktopApps.handshakeFailed {
                    model.desktopActions[key] = nil
                    return
                }
                if let space = error as? DesktopSpaceFailure {
                    model.desktopCapacity[key] = space
                    model.desktopActions[key] = nil
                    return
                }
                if error as? DesktopAppError == .insufficientSpace {
                    model.desktopCapacity[key] = .checkFailed(target: .host(.accountDisk, requiredBytes: DesktopArtifactStore.minimumHostBytes))
                    model.desktopActions[key] = nil
                    return
                }
                // The durable pending job owns its failure row while guestd can still retry it.
                if let pending = rt.desktopApps.pendingInstall,
                   packageFailure != nil || (openingUpgrade && pending == pendingInstall),
                   let job = rt.desktopAppProjection.job, job.id == pending.jobID, job.kind == pending.kind, job.state == .failed {
                    model.desktopActions[key] = nil
                    return
                }
                model.desktopActions[key] = .init(failure: error is KeyringTimeout ? .keyringTimeout : packageFailure ?? .open)
            }
        }
    }

    func exitDesktop(_ rt: AccountRuntime) {
        guard model.selected === rt, desktopRow(for: rt)?.spec.exit == .available,
              let target = rt.desktopApps.exitTarget else { return }
        let key = ObjectIdentifier(rt)
        let action = DesktopAppAction(work: .exiting)
        model.desktopActions[key] = action
        Task { [weak self, weak rt] in
            guard let self, let rt else { return }
            let model = self.model
            guard model.desktopActions[key]?.id == action.id else { return }
            do {
                try await rt.desktopApps.exit(target)
                if model.desktopActions[key]?.id == action.id { model.desktopActions[key] = nil }
            } catch {
                guard model.desktopActions[key]?.id == action.id else { return }
                let unknown = (error as? DesktopGuest.Code) == .stopUnverified ||
                    (error as? DesktopAppError) == .stopUnverified || !rt.desktopApps.hasControl
                model.desktopActions[key] = .init(failure: unknown ? .stopUnverified : .exit)
            }
        }
    }

    func markDesktopReinstall(_ id: AccountID) {
        model.desktopReinstallAccounts.insert(id)
    }

    func performDesktopRemedy(_ remedy: DesktopAppRowSpec.Remedy, for rt: AccountRuntime) {
        switch remedy {
        case .bind: model.presentGlobalSheet(.replaceNode(rt))
        case .start: model.powerToggle(rt)
        case .restart: model.restart(rt)
        case .shutdown: model.shutdown(rt)
        case .grantDesktop:
            guard model.selected === rt, model.canPresentGlobalSheet, !model.isQuitting else { return }
            rt.desktopApps.refreshRegistration()
            guard desktopRow(for: rt)?.spec.remedy == .grantDesktop,
                  let grant = rt.desktopApps.presentation.grant, rt.lifecycleRefusal == nil else {
                model.showToast("环境状态已变化，请重试")
                return
            }
            model.dialog = .desktopGrant(.init(runtime: rt, grant: grant, running: rt.vmState != .stopped))
        case .exportBackup: model.presentGlobalSheet(.exportBackup(rt))
        case .reload: model.store.desktopCatalog.reload()
        case .retryBase: model.retryBackgroundBaseUpdate()
        case .recheckCatalog: recheckDesktopCatalog(for: rt)
        case .retryUpgrade: retryAccountUpgrade(for: rt)
        case .openBrowser: model.setTab(.browser)
        case .revealUpgradeLog: revealUpgradeLog(for: rt)
        case .checkUpdate:
            if model.updater.availability.isAvailable {
                model.checkForAppUpdates()
            } else if model.presentGlobalSheet(.preferences) {
                model.checkForAppUpdates()
            }
        }
    }

    func capacityWarning(for rt: AccountRuntime) -> DesktopSpaceFailure? {
        model.desktopCapacity[ObjectIdentifier(rt)]
    }

    func recheckDesktopCapacity(_ rt: AccountRuntime, warning: DesktopSpaceFailure,
                                retryDelay: Duration = .seconds(5)) async {
        let key = ObjectIdentifier(rt)
        while !Task.isCancelled, model.selected === rt, model.desktopCapacity[key] == warning {
            do {
                try await rt.desktopApps.recheckCapacity(warning)
                guard !Task.isCancelled, model.desktopCapacity[key] == warning else { return }
                model.desktopCapacity[key] = nil
                return
            } catch let updated as DesktopSpaceFailure where updated != warning {
                guard !Task.isCancelled, model.desktopCapacity[key] == warning else { return }
                model.desktopCapacity[key] = updated
                return
            } catch {
                do { try await Task.sleep(for: retryDelay) } catch { return }
            }
        }
    }
}

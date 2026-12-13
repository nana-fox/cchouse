import AppKit
import CCHouseKit
import Combine
import Foundation
import Sparkle

/// Production Sparkle 2 adapter; lives exclusively in the `cchouse` executable target so neither
/// `CCHouseKit`, `CCHCore`, nor unit tests link against Sparkle.
@MainActor
final class SparkleUpdater: NSObject, AppUpdating, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    let availability: AppUpdateAvailability

    private var controller: SPUStandardUpdaterController!
    private var host: AppUpdaterHost?
    private var started = false
    private var scheduledReminderVersion: String?
    private var observations: [NSKeyValueObservation] = []
    private let stateSubject = PassthroughSubject<Void, Never>()

    var stateDidChange: AnyPublisher<Void, Never> { stateSubject.eraseToAnyPublisher() }

    init(environment: AppUpdateEnvironment = AppUpdateEnvironment()) {
        self.availability = environment.availability()
        super.init()
        self.controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: self,
            userDriverDelegate: self
        )
    }

    var canCheckForUpdates: Bool {
        guard availability.isAvailable else { return false }
        if host?.relaunchCoordinator.hasPendingRelaunch == true { return true }
        return started && controller.updater.canCheckForUpdates
    }

    var automaticallyChecksForUpdates: Bool {
        get {
            guard availability.isAvailable else { return false }
            return controller.updater.automaticallyChecksForUpdates
        }
        set {
            guard availability.isAvailable else { return }
            guard controller.updater.automaticallyChecksForUpdates != newValue else { return }
            controller.updater.automaticallyChecksForUpdates = newValue
            publishStateChange()
        }
    }

    var automaticallyDownloadsUpdates: Bool {
        get {
            guard availability.isAvailable else { return false }
            return controller.updater.automaticallyDownloadsUpdates
        }
        set {
            guard availability.isAvailable else { return }
            guard controller.updater.automaticallyDownloadsUpdates != newValue else { return }
            controller.updater.automaticallyDownloadsUpdates = newValue
            publishStateChange()
        }
    }

    var pendingReminderVersion: String? {
        guard availability.isAvailable else { return nil }
        return host?.relaunchCoordinator.postponedReminderVersion ?? scheduledReminderVersion
    }

    var deferredStatusMessage: String? {
        guard availability.isAvailable else { return nil }
        return host?.relaunchCoordinator.deferredStatusMessage
    }

    func startIfEligible(host: AppUpdaterHost) {
        self.host = host
        host.relaunchCoordinator.onStateChange = { [weak self] in
            self?.publishStateChange()
        }
        // 5-fold non-production / isolation gate: never call startUpdater(), touch UserDefaults,
        // or perform any network activity when suppressed.
        guard availability == .available, !started else { return }
        started = true
        observeUpdater()
        controller.startUpdater()
        publishStateChange()
    }

    func checkForUpdates() {
        if case .unavailable(let suppression) = availability {
            host?.showNotice(suppression.notice)
            return
        }
        if host?.relaunchCoordinator.resumePendingRelaunchIfAny() == true {
            return
        }
        guard started, controller.updater.canCheckForUpdates else { return }
        host?.activateIfAllowed()
        controller.checkForUpdates(nil)
    }

    func openPendingReminder() {
        if case .unavailable(let suppression) = availability {
            host?.showNotice(suppression.notice)
            return
        }
        if host?.relaunchCoordinator.resumePendingRelaunchIfAny() == true {
            return
        }
        guard started else { return }
        host?.activateIfAllowed()
        controller.checkForUpdates(nil)
    }

    private func observeUpdater() {
        let updater = controller.updater
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.publishStateChange() }
            },
            updater.observe(\.automaticallyChecksForUpdates, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.publishStateChange() }
            },
            updater.observe(\.automaticallyDownloadsUpdates, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.publishStateChange() }
            },
        ]
    }

    private func publishStateChange() {
        stateSubject.send()
    }

    // MARK: SPUUpdaterDelegate

    func updater(_ updater: SPUUpdater,
                 shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard let coordinator = host?.relaunchCoordinator else { return false }
        return coordinator.shouldPostponeRelaunch(version: item.displayVersionString, installHandler: installHandler)
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        host?.relaunchCoordinator.prepareForTermination()
    }

    // MARK: SPUStandardUserDriverDelegate

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        MainActor.assumeIsolated {
            AppUpdateGentleReminderPolicy.shouldShowScheduledUpdateImmediately(
                appIsActive: host?.isAppActive() ?? false,
                hasVisibleWindow: host?.hasVisibleWindow() ?? false,
                hasBlockingModal: host?.hasBlockingModal() ?? false,
                immediateFocus: immediateFocus
            )
        }
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        let version = update.displayVersionString
        let userInitiated = state.userInitiated
        MainActor.assumeIsolated {
            if !handleShowingUpdate || !userInitiated {
                scheduledReminderVersion = version
            } else {
                scheduledReminderVersion = nil
            }
            publishStateChange()
        }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        MainActor.assumeIsolated {
            scheduledReminderVersion = nil
            publishStateChange()
        }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated {
            scheduledReminderVersion = nil
            host?.relaunchCoordinator.cancelSession()
            publishStateChange()
        }
    }
}

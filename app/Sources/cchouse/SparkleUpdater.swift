import AppKit
import CCHouseKit
import Combine
import Foundation
import os
import Sparkle

/// Production Sparkle 2 adapter; lives exclusively in the `cchouse` executable target so neither
/// `CCHouseKit`, `CCHCore`, nor unit tests link against Sparkle.
@MainActor
final class SparkleUpdater: NSObject, AppUpdating, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private static let logger = Logger(subsystem: "com.cchouse.app", category: "Updater")

    let availability: AppUpdateAvailability

    private var controller: SPUStandardUpdaterController?
    private var host: AppUpdaterHost?
    private var started = false
    private var scheduledReminderVersion: String?
    private var failureTracker = AppUpdateFailureTracker()
    private var observations: [NSKeyValueObservation] = []
    private let stateSubject = PassthroughSubject<Void, Never>()

    var stateDidChange: AnyPublisher<Void, Never> { stateSubject.eraseToAnyPublisher() }

    init(environment: AppUpdateEnvironment = AppUpdateEnvironment()) {
        self.availability = environment.availability()
        super.init()
    }

    var canCheckForUpdates: Bool {
        guard availability.isAvailable, let controller else { return false }
        if host?.relaunchCoordinator.hasPendingRelaunch == true { return true }
        return started && controller.updater.canCheckForUpdates
    }

    var automaticallyChecksForUpdates: Bool {
        get {
            guard availability.isAvailable, let controller else { return false }
            return controller.updater.automaticallyChecksForUpdates
        }
        set {
            guard availability.isAvailable, let controller else { return }
            guard controller.updater.automaticallyChecksForUpdates != newValue else { return }
            controller.updater.automaticallyChecksForUpdates = newValue
            publishStateChange()
        }
    }

    var automaticallyDownloadsUpdates: Bool {
        get {
            guard availability.isAvailable, let controller else { return false }
            return controller.updater.automaticallyDownloadsUpdates
        }
        set {
            guard availability.isAvailable, let controller else { return }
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

    var lastDownloadFailure: AppUpdateDownloadFailure? {
        guard availability.isAvailable else { return nil }
        return failureTracker.lastFailure
    }

    func startIfEligible(host: AppUpdaterHost) {
        self.host = host
        host.relaunchCoordinator.onStateChange = { [weak self] in
            self?.publishStateChange()
        }
        // Non-production / isolation gate: never instantiate SPUStandardUpdaterController,
        // never call startUpdater(), never touch UserDefaults or network when suppressed.
        guard availability == .available, !started else { return }
        let controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: self,
            userDriverDelegate: self
        )
        self.controller = controller
        started = true
        observeUpdater(controller.updater)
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
        guard started, let controller, controller.updater.canCheckForUpdates else { return }
        if failureTracker.beginCheckOrClear() { publishStateChange() }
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
        guard started, let controller else { return }
        if failureTracker.beginCheckOrClear() { publishStateChange() }
        host?.activateIfAllowed()
        controller.checkForUpdates(nil)
    }

    private func observeUpdater(_ updater: SPUUpdater) {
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

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        let kind: AppUpdateCheckKind
        switch updateCheck {
        case .updates: kind = .manual
        case .updatesInBackground: kind = .background
        case .updateInformation: kind = .informational
        @unknown default: kind = .background
        }
        if failureTracker.willPerformUpdateCheck(kind) {
            publishStateChange()
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        if failureTracker.clearOnSuccess() { publishStateChange() }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        if failureTracker.clearOnSuccess() { publishStateChange() }
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        if failureTracker.clearOnSuccess() { publishStateChange() }
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        let version = item.displayVersionString
        let (summary, changed) = failureTracker.recordDownloadFailure(version: version, error: error)
        Self.logger.error("Sparkle download failed version=\(version, privacy: .public) reason=\(summary.userReason, privacy: .public) detail=\(summary.logSummary, privacy: .public)")
        if changed { publishStateChange() }
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let (summary, changed) = failureTracker.recordAbort(error: error)
        if !summary.isCancellationOrNoUpdate {
            Self.logger.error("Sparkle update aborted reason=\(summary.userReason, privacy: .public) detail=\(summary.logSummary, privacy: .public)")
        }
        if changed { publishStateChange() }
    }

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

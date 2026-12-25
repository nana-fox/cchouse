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

    private var updater: SPUUpdater?
    private var host: AppUpdaterHost?
    private var appcast = AppcastRetry()
    private var download = PackageDownloadRetry<DownloadTarget>()
    private var retryWhenReady = false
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
        guard availability.isAvailable, let updater else { return false }
        if host?.relaunchCoordinator.hasPendingRelaunch == true { return true }
        return updater.canCheckForUpdates
    }

    var automaticallyChecksForUpdates: Bool {
        get {
            guard availability.isAvailable, let updater else { return false }
            return updater.automaticallyChecksForUpdates
        }
        set {
            guard availability.isAvailable, let updater else { return }
            guard updater.automaticallyChecksForUpdates != newValue else { return }
            updater.automaticallyChecksForUpdates = newValue
            publishStateChange()
        }
    }

    var automaticallyDownloadsUpdates: Bool {
        get {
            guard availability.isAvailable, let updater else { return false }
            return updater.automaticallyDownloadsUpdates
        }
        set {
            guard availability.isAvailable, let updater else { return }
            guard updater.automaticallyDownloadsUpdates != newValue else { return }
            updater.automaticallyDownloadsUpdates = newValue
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
        guard availability == .available, updater == nil else { return }
        let driver = AppcastUserDriver(hostBundle: .main, delegate: self)
        driver.handles = { [weak self] in self?.handlesNetworkError($0) == true }
        driver.resume = { [weak self] in self?.download.resume($0) == true }
        driver.approve = { [weak self] in self?.download.approve($0) }
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        do {
            try updater.start()
            self.updater = updater
            observeUpdater(updater)
        } catch {
            recordAbort(error)
            host.showNotice("无法启动应用更新，请检查是否安装了完整的正式版。")
        }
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
        guard let updater, updater.canCheckForUpdates else { return }
        if failureTracker.beginCheckOrClear() { publishStateChange() }
        host?.activateIfAllowed()
        updater.checkForUpdates()
    }

    func openPendingReminder() {
        if case .unavailable(let suppression) = availability {
            host?.showNotice(suppression.notice)
            return
        }
        if host?.relaunchCoordinator.resumePendingRelaunchIfAny() == true {
            return
        }
        guard let updater else { return }
        if failureTracker.beginCheckOrClear() { publishStateChange() }
        host?.activateIfAllowed()
        updater.checkForUpdates()
    }

    private func observeUpdater(_ updater: SPUUpdater) {
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.publishStateChange()
                    if self.retryWhenReady { self.retryManualCheck() }
                }
            },
            updater.observe(\.automaticallyChecksForUpdates, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.publishStateChange() }
            },
            updater.observe(\.automaticallyDownloadsUpdates, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.publishStateChange() }
            },
        ]
    }

    // Scheduling the next daily check can briefly disable checks after cycle completion.
    private func retryManualCheck() {
        retryWhenReady = !canCheckForUpdates
        if !retryWhenReady { checkForUpdates() }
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
        @unknown default: kind = .informational
        }
        retryWhenReady = false
        if kind != .manual { download = .idle }
        appcast.begin(kind)
        if failureTracker.willPerformUpdateCheck(kind) {
            publishStateChange()
        }
    }

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        self.appcast.endFeed()
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        appcast.endFeed() // Also covers resumed updates that bypass the feed.
        if failureTracker.clearOnSuccess() { publishStateChange() }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        if failureTracker.clearOnSuccess() { publishStateChange() }
    }

    func userDidCancelDownload(_ updater: SPUUpdater) {
        download = .idle
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        download = .idle
        if failureTracker.clearOnSuccess() { publishStateChange() }
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        // The cycle error retains the outer SUDownloadError. Wait for it before
        // publishing a failure for a user-approved package that may be retried.
        if case .downloading = download { return }
        recordDownloadFailure(version: item.displayVersionString, error: error)
    }

    private func recordDownloadFailure(version: String, error: Error) {
        let (summary, changed) = failureTracker.recordDownloadFailure(version: version, error: error)
        Self.logger.error("Sparkle download failed version=\(version, privacy: .public) reason=\(summary.userReason, privacy: .public) detail=\(summary.logSummary, privacy: .public)")
        if changed { publishStateChange() }
    }

    private func handlesNetworkError(_ error: Error) -> Bool {
        download.handles(error) || appcast.handles(error)
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        guard !handlesNetworkError(error) else { return }
        if case .downloading(let item, _) = download {
            recordDownloadFailure(version: item.version, error: error)
        } else {
            recordAbort(error)
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        // This cycle has ended. Never nest an appcast retry inside a package retry.
        switch download.finish(error) {
        case .retry(let item):
            appcast.endFeed()
            download.recheck(item)
            updater.checkForUpdates()
            return
        case .offerRetry(let item):
            appcast.endFeed()
            guard let error else { return }
            recordDownloadFailure(version: item.version, error: error)
            if let failure = lastDownloadFailure {
                AppUpdateNetworkAlert.present(reason: failure.reason, downloading: true) { [weak self] in
                    guard let self else { return }
                    // A scheduled check can supersede an alert left open overnight.
                    // Still honor the click, but require fresh consent in that case.
                    if self.lastDownloadFailure == failure { self.download.recheck(item) }
                    self.retryManualCheck()
                }
            }
            return
        case .none:
            break
        }
        let handled = error.map(appcast.handles) ?? false
        let action = appcast.finish(error, automaticChecks: updater.automaticallyChecksForUpdates)
        // Sparkle has released its driver and cleared sessionInProgress at this point.
        if case .retry(let kind) = action {
            if kind == .manual { updater.checkForUpdates() }
            else { updater.checkForUpdatesInBackground() }
            return
        }
        if handled, let error { recordAbort(error) }
        if action == .offerRetry, let reason = lastDownloadFailure?.reason {
            AppUpdateNetworkAlert.present(reason: reason) { [weak self] in self?.retryManualCheck() }
        }
    }

    private func recordAbort(_ error: Error) {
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

/// Include the entire signed entry (including enclosure signature) and resolved URL.
/// A changed offer always goes through Sparkle's normal confirmation UI.
private struct DownloadTarget: Equatable {
    let version: String
    let url: URL
    let properties: NSDictionary

    init?(_ item: SUAppcastItem, state: SPUUserUpdateState) {
        guard state.stage == .notDownloaded, !item.isInformationOnlyUpdate,
              item.signingValidationStatus == .succeeded, let url = item.fileURL else { return nil }
        self.version = item.displayVersionString
        self.url = url
        self.properties = item.propertiesDictionary as NSDictionary
    }
}

private final class AppcastUserDriver: SPUStandardUserDriver {
    var handles: ((Error) -> Bool)?
    var resume: ((DownloadTarget?) -> Bool)?
    var approve: ((DownloadTarget) -> Void)?

    override func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let target = DownloadTarget(appcastItem, state: state)
        if resume?(target) == true {
            // Normally super.showUpdateFound closes the cancellable checking window.
            super.dismissUpdateInstallation()
            reply(.install)
            return
        }
        super.showUpdateFound(with: appcastItem, state: state) { [weak self] choice in
            if choice == .install, let target { self?.approve?(target) }
            reply(choice)
        }
    }

    // Sparkle presents errors before the cycle-completion callback.
    override func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        if handles?(error) == true {
            acknowledgement()
        } else {
            super.showUpdaterError(error, acknowledgement: acknowledgement)
        }
    }
}

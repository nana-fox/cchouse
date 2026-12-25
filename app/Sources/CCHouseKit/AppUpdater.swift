import AppKit
import CCHCore
import Combine
import Foundation

/// Why the in-app updater must not start (zero network requests, zero UserDefaults writes, zero UI).
public enum AppUpdateSuppression: String, Equatable, CaseIterable, Sendable {
    /// Local development bundle (`com.cchouse.app.dev`).
    case devBuild
    /// Not running from the signed production `com.cchouse.app` `.app` bundle (e.g. `swift run`).
    case nonProductionBundle
    /// Automated background execution (`CCH_BACKGROUND=1`).
    case backgroundMode
    /// Isolated data root (`CCHOUSE_HOME` set to a path other than the release default).
    case customDataRoot
    /// UI preview / snapshot mode (`CCH_UI_PREVIEW=1`).
    case uiPreview
    /// App is mounted read-only (e.g. inside a DMG) or running from an App Translocation path.
    case readOnlyOrTranslocated

    public var notice: String {
        switch self {
        case .devBuild: return "开发版不检查更新"
        case .nonProductionBundle: return "仅正式 cchouse.app 支持自动更新"
        case .backgroundMode: return "后台模式不检查更新"
        case .customDataRoot: return "独立数据目录不检查更新"
        case .uiPreview: return "预览模式不检查更新"
        case .readOnlyOrTranslocated: return "请将 cchouse 移到「应用程序」后再更新"
        }
    }
}

/// Whether the in-app updater is eligible to start and interact with Sparkle.
public enum AppUpdateAvailability: Equatable, Sendable {
    case available
    case unavailable(AppUpdateSuppression)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    public var suppression: AppUpdateSuppression? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

/// Pure evaluator for the non-production / isolation conditions that suppress Sparkle startup.
public struct AppUpdateEnvironment: Equatable, Sendable {
    public static let productionBundleID = "com.cchouse.app"

    public var devBuild: Bool
    public var bundleIdentifier: String?
    public var environment: [String: String]
    public var defaultDataRoot: URL
    public var bundlePath: String
    public var isReadOnlyVolume: Bool

    public init(devBuild: Bool = DevBuild.current,
                bundleIdentifier: String? = Bundle.main.bundleIdentifier,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                defaultDataRoot: URL = CCHPaths.defaultRoot(),
                bundlePath: String = Bundle.main.bundleURL.path,
                isReadOnlyVolume: Bool? = nil) {
        self.devBuild = devBuild
        self.bundleIdentifier = bundleIdentifier
        self.environment = environment
        self.defaultDataRoot = defaultDataRoot
        self.bundlePath = bundlePath
        self.isReadOnlyVolume = isReadOnlyVolume ?? Self.volumeIsReadOnly(atPath: bundlePath)
    }

    /// Returns every active suppression condition in deterministic priority order.
    public func suppressions() -> [AppUpdateSuppression] {
        var reasons: [AppUpdateSuppression] = []
        if devBuild {
            reasons.append(.devBuild)
        } else if !Self.isProductionAppBundle(bundleIdentifier: bundleIdentifier, bundlePath: bundlePath) {
            reasons.append(.nonProductionBundle)
        }
        if environment[AppDelegate.backgroundKey] == "1" {
            reasons.append(.backgroundMode)
        }
        if Self.hasCustomDataRoot(environment: environment, defaultDataRoot: defaultDataRoot) {
            reasons.append(.customDataRoot)
        }
        if environment["CCH_UI_PREVIEW"] == "1" {
            reasons.append(.uiPreview)
        }
        if isReadOnlyVolume || Self.isTranslocatedPath(bundlePath) {
            reasons.append(.readOnlyOrTranslocated)
        }
        return reasons
    }

    public static func isProductionAppBundle(bundleIdentifier: String?, bundlePath: String) -> Bool {
        bundleIdentifier == productionBundleID && bundlePath.hasSuffix(".app")
    }

    public func availability() -> AppUpdateAvailability {
        suppressions().first.map(AppUpdateAvailability.unavailable) ?? .available
    }

    public static func hasCustomDataRoot(environment: [String: String], defaultDataRoot: URL) -> Bool {
        guard let raw = environment["CCHOUSE_HOME"], !raw.isEmpty else { return false }
        let expanded = (raw as NSString).expandingTildeInPath
        let configured = URL(fileURLWithPath: expanded, isDirectory: true)
        let standardConfigured = configured.standardizedFileURL.path
        let standardDefault = defaultDataRoot.standardizedFileURL.path
        if standardConfigured == standardDefault { return false }
        let resolvedConfigured = configured.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedDefault = defaultDataRoot.resolvingSymlinksInPath().standardizedFileURL.path
        return resolvedConfigured != resolvedDefault
    }

    public static func isTranslocatedPath(_ path: String) -> Bool {
        if path.contains("/AppTranslocation/") { return true }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return resolved.contains("/AppTranslocation/")
    }

    public static func volumeIsReadOnly(atPath path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        if let values = try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           let readOnly = values.volumeIsReadOnly {
            return readOnly
        }
        var info = statfs()
        guard statfs(path, &info) == 0 else { return false }
        return (info.f_flags & UInt32(MNT_RDONLY)) != 0
    }
}

/// Snapshot of live cchouse work checked before allowing an updater-triggered relaunch.
public struct AppUpdateActivitySnapshot: Equatable, Sendable {
    public var accountOperation: String?
    public var accountUpgrading: Bool
    public var baseSetupWorking: Bool
    public var claudeCacheWorking: Bool
    public var backupTransferActivity: String?
    public var desktopAppActivity: String?
    public var pluginActivity: String?
    public var runningAccountCount: Int

    public init(accountOperation: String? = nil,
                accountUpgrading: Bool = false,
                baseSetupWorking: Bool = false,
                claudeCacheWorking: Bool = false,
                backupTransferActivity: String? = nil,
                desktopAppActivity: String? = nil,
                pluginActivity: String? = nil,
                runningAccountCount: Int = 0) {
        self.accountOperation = accountOperation
        self.accountUpgrading = accountUpgrading
        self.baseSetupWorking = baseSetupWorking
        self.claudeCacheWorking = claudeCacheWorking
        self.backupTransferActivity = backupTransferActivity
        self.desktopAppActivity = desktopAppActivity
        self.pluginActivity = pluginActivity
        self.runningAccountCount = runningAccountCount
    }
}

/// Pure decision for whether Sparkle may relaunch right now, must ask to shut down VMs, or must wait.
public enum AppUpdateRelaunchDecision: Equatable, Sendable {
    case allowNow
    case confirmShutdown(runningCount: Int)
    case deferUntilIdle(reason: String)
}

public enum AppUpdateRelaunchGate {
    public static func evaluate(_ snapshot: AppUpdateActivitySnapshot) -> AppUpdateRelaunchDecision {
        if let op = snapshot.accountOperation, !op.isEmpty {
            return .deferUntilIdle(reason: op)
        }
        if snapshot.accountUpgrading {
            return .deferUntilIdle(reason: "升级环境")
        }
        if snapshot.baseSetupWorking {
            return .deferUntilIdle(reason: "准备系统组件")
        }
        if snapshot.claudeCacheWorking {
            return .deferUntilIdle(reason: "下载 Claude Code")
        }
        if let transfer = snapshot.backupTransferActivity, !transfer.isEmpty {
            return .deferUntilIdle(reason: transfer)
        }
        if let desktop = snapshot.desktopAppActivity, !desktop.isEmpty {
            return .deferUntilIdle(reason: desktop)
        }
        if let plugin = snapshot.pluginActivity, !plugin.isEmpty {
            return .deferUntilIdle(reason: plugin)
        }
        if snapshot.runningAccountCount > 0 {
            return .confirmShutdown(runningCount: snapshot.runningAccountCount)
        }
        return .allowNow
    }

    public static func deferredMessage(reason: String) -> String {
        "正在\(reason)，完成后自动更新"
    }

    public static func shutdownConfirmationTitle() -> String {
        "关闭运行中的环境并更新？"
    }

    public static func shutdownConfirmationMessage(runningCount: Int) -> String {
        "将安全关闭 \(runningCount) 个环境后更新，请先保存工作。"
    }
}

/// Pure policy deciding whether Sparkle's standard driver may show a scheduled update alert immediately,
/// or should hand off to cchouse's non-intrusive gentle reminder (menu bar + Preferences).
public enum AppUpdateGentleReminderPolicy {
    public static func shouldShowScheduledUpdateImmediately(appIsActive: Bool,
                                                            hasVisibleWindow: Bool,
                                                            hasBlockingModal: Bool = false,
                                                            immediateFocus: Bool) -> Bool {
        appIsActive && hasVisibleWindow && !hasBlockingModal && immediateFocus
    }
}

/// Structured classification of an updater error (for both privacy-safe logging and concise UI copy).
public struct AppUpdateErrorSummary: Equatable, Sendable {
    public var userReason: String
    public var logSummary: String
    public var isNoUpdate: Bool
    public var isCancellation: Bool

    public var isCancellationOrNoUpdate: Bool { isNoUpdate || isCancellation }

    public init(userReason: String,
                logSummary: String,
                isNoUpdate: Bool = false,
                isCancellation: Bool = false) {
        self.userReason = userReason
        self.logSummary = logSummary
        self.isNoUpdate = isNoUpdate
        self.isCancellation = isCancellation
    }
}

/// Last in-app update download/check failure surfaced gently inside Preferences → cchouse.
public struct AppUpdateDownloadFailure: Equatable, Sendable {
    public var version: String?
    public var reason: String
    public var occurredAt: Date

    public init(version: String? = nil, reason: String, occurredAt: Date = Date()) {
        self.version = version
        self.reason = reason
        self.occurredAt = occurredAt
    }

    /// Concise Chinese status line shown inline in Preferences → cchouse.
    public var inlineMessage: String {
        if let version, !version.isEmpty {
            let label = version.hasPrefix("v") || version.hasPrefix("V") ? version : "v\(version)"
            return "上次下载 \(label) 失败（\(reason)）"
        }
        return "上次更新失败（\(reason)）"
    }

    /// Pure classifier that inspects the `NSError` / `NSUnderlyingError` chain and CFStream error codes
    /// (such as `-9816` `errSSLClosedNoNotify`) without leaking URLs, headers, or local paths.
    public static func classify(_ error: Error) -> AppUpdateErrorSummary {
        if error is CancellationError {
            return AppUpdateErrorSummary(userReason: "已取消", logSummary: "CancellationError", isCancellation: true)
        }
        let chain = errorChain(from: error as NSError, maxDepth: 8)
        let logParts = chain.map { entry -> String in
            var fields = ["domain=\(entry.domain)", "code=\(entry.code)"]
            if let streamDomain = entry.cfStreamDomain {
                fields.append("cfStreamDomain=\(streamDomain)")
            }
            if let streamCode = entry.cfStreamCode {
                fields.append("cfStreamCode=\(streamCode)")
            }
            return fields.joined(separator: " ")
        }
        let logSummary = logParts.joined(separator: " -> ")

        let isNoUpdate = chain.contains { $0.domain == "SUSparkleErrorDomain" && $0.code == 1001 }
        let isCancellation = chain.contains { entry in
            (entry.domain == NSURLErrorDomain && entry.code == NSURLErrorCancelled)
                || (entry.domain == "SUSparkleErrorDomain" && (entry.code == 4007 || entry.code == 4008))
        }
        if isNoUpdate {
            return AppUpdateErrorSummary(userReason: "已是最新版本", logSummary: logSummary, isNoUpdate: true)
        }
        if isCancellation {
            return AppUpdateErrorSummary(userReason: "已取消", logSummary: logSummary, isCancellation: true)
        }

        let reason = userReason(for: chain)
        return AppUpdateErrorSummary(userReason: reason, logSummary: logSummary)
    }

    private struct ErrorLink {
        let domain: String
        let code: Int
        let cfStreamDomain: Int?
        let cfStreamCode: Int?
    }

    private static func errorChain(from root: NSError, maxDepth: Int) -> [ErrorLink] {
        var result: [ErrorLink] = []
        var queue: [NSError] = [root]
        var index = 0
        while index < queue.count && result.count < maxDepth {
            let current = queue[index]
            index += 1
            let userInfo = current.userInfo
            let streamDomain = (userInfo["_kCFStreamErrorDomainKey"] as? NSNumber)?.intValue
            let streamCode = (userInfo["_kCFStreamErrorCodeKey"] as? NSNumber)?.intValue
            result.append(ErrorLink(domain: current.domain,
                                    code: current.code,
                                    cfStreamDomain: streamDomain,
                                    cfStreamCode: streamCode))
            if let underlying = userInfo[NSUnderlyingErrorKey] as? NSError {
                queue.append(underlying)
            }
            if let multiple = userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
                queue.append(contentsOf: multiple)
            }
        }
        return result
    }

    // Sparkle wraps both feed and package downloads in SUDownloadError (2001).
    // A generic TLS failure is ambiguous. Require evidence of the peer closing the connection.
    static func isNetworkDownload(_ error: Error, includeUnreachable: Bool) -> Bool {
        let chain = errorChain(from: error as NSError, maxDepth: 8)
        guard chain.first?.domain == "SUSparkleErrorDomain", chain.first?.code == 2001,
              chain.count < 8, chain.contains(where: { $0.domain == NSURLErrorDomain }) else { return false }
        return chain.dropFirst().allSatisfy { link in
            switch link.domain {
            case "SUSparkleErrorDomain": return link.code == 2001
            case NSURLErrorDomain, "kCFErrorDomainCFNetwork":
                switch link.code {
                case NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost: return true
                case NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost,
                     NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
                    return includeUnreachable
                case NSURLErrorSecureConnectionFailed:
                    return link.cfStreamDomain == 3 && [-9816, -9806, -9805].contains(link.cfStreamCode ?? 0)
                default: return false
                }
            case NSPOSIXErrorDomain:
                if includeUnreachable && [Int(ECONNREFUSED), Int(ENETUNREACH), Int(EHOSTUNREACH)].contains(link.code) {
                    return true
                }
                return [Int(ETIMEDOUT), Int(ECONNRESET), Int(ECONNABORTED), Int(EPIPE)].contains(link.code)
            default: return false
            }
        }
    }

    private static func userReason(for chain: [ErrorLink]) -> String {
        // Prefer specific CFStream SSL peer-close codes (e.g. -9816 errSSLClosedNoNotify).
        for link in chain {
            if let code = link.cfStreamCode, [-9816, -9806, -9805].contains(code) {
                return "网络连接中断"
            }
        }
        // Prefer specific NSURLErrorDomain root causes over outer Sparkle wrappers.
        for link in chain where link.domain == NSURLErrorDomain {
            switch link.code {
            case NSURLErrorTimedOut:
                return "连接超时"
            case NSURLErrorNetworkConnectionLost:
                return "网络连接中断"
            case NSURLErrorNotConnectedToInternet:
                return "网络未连接"
            case NSURLErrorCannotConnectToHost,
                 NSURLErrorCannotFindHost,
                 NSURLErrorDNSLookupFailed,
                 NSURLErrorCannotLoadFromNetwork:
                return "无法连接更新服务器"
            case NSURLErrorSecureConnectionFailed,
                 NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid,
                 NSURLErrorClientCertificateRejected,
                 NSURLErrorClientCertificateRequired:
                return "安全连接失败"
            case NSURLErrorBadServerResponse,
                 NSURLErrorZeroByteResource,
                 NSURLErrorCannotDecodeRawData:
                return "更新服务器响应异常"
            default:
                continue
            }
        }
        for link in chain where link.domain == "SUSparkleErrorDomain" {
            switch link.code {
            case 2001:
                return "下载中断"
            case 1000, 1002:
                return "无法获取更新信息"
            case 3000, 3001, 3002:
                return "更新包校验失败"
            case 4012:
                return "缺少写入权限"
            default:
                continue
            }
        }
        return "下载失败"
    }
}

/// Kind of Sparkle update check reported to `updater(_:mayPerform:)`.
public enum AppUpdateCheckKind: Equatable, Sendable {
    case manual
    case background
    case informational
}

/// One extra Sparkle cycle per check. Only the feed phase may consume this budget.
public struct AppcastRetry {
    public enum Action: Equatable {
        case retry(AppUpdateCheckKind)
        case offerRetry
        case none
    }

    private var fetching: AppUpdateCheckKind?
    private var retrying: AppUpdateCheckKind?

    public init() {}

    public mutating func begin(_ kind: AppUpdateCheckKind) {
        fetching = kind == .informational ? nil : kind
    }

    public mutating func endFeed() {
        fetching = nil
        retrying = nil
    }

    public func handles(_ error: Error) -> Bool {
        fetching != nil && AppUpdateDownloadFailure.isNetworkDownload(error, includeUnreachable: fetching == .manual)
    }

    public mutating func finish(_ error: Error?, automaticChecks: Bool) -> Action {
        guard let kind = fetching, let error, handles(error),
              kind == .manual || automaticChecks else {
            endFeed()
            return .none
        }
        // Offline/DNS failures get a manual retry button, never an automatic request.
        let shouldRetry = retrying != kind && AppUpdateDownloadFailure.isNetworkDownload(error, includeUnreachable: false)
        endFeed()
        if !shouldRetry { return kind == .manual ? .offerRetry : .none }
        retrying = kind
        return .retry(kind)
    }
}

/// Consent applies to one exact update. A retry rechecks the signed feed and may
/// repeat only the download, never an extraction or an install/relaunch decision.
public enum PackageDownloadRetry<Item: Equatable> {
    case idle
    case checking(Item)
    case downloading(Item, retried: Bool)

    public enum Action: Equatable {
        case none
        case retry(Item)
        case offerRetry(Item)
    }

    public init() { self = .idle }

    public mutating func approve(_ item: Item) { self = .downloading(item, retried: false) }
    public mutating func recheck(_ item: Item) { self = .checking(item) }

    public mutating func resume(_ item: Item?) -> Bool {
        guard case .checking(let expected) = self, expected == item else {
            self = .idle
            return false
        }
        self = .downloading(expected, retried: true)
        return true
    }

    public func handles(_ error: Error) -> Bool {
        if case .idle = self { return false }
        return AppUpdateDownloadFailure.isNetworkDownload(error, includeUnreachable: true)
    }

    public mutating func finish(_ error: Error?) -> Action {
        defer { self = .idle }
        guard let error, handles(error) else { return .none }
        switch self {
        case .downloading(let item, retried: false)
            where AppUpdateDownloadFailure.isNetworkDownload(error, includeUnreachable: false):
            return .retry(item)
        case .downloading(let item, _), .checking(let item):
            return .offerRetry(item)
        case .idle:
            return .none
        }
    }
}

@MainActor
public enum AppUpdateNetworkAlert {
    static func make(reason: String, downloading: Bool = false) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = downloading ? "无法下载更新" : "无法检查更新"
        alert.informativeText = "\(reason)。请检查网络后重试。"
        alert.addButton(withTitle: "重试")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        return alert
    }

    public static func present(reason: String, downloading: Bool = false, retry: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated {
                if make(reason: reason, downloading: downloading).runModal() == .alertFirstButtonReturn { retry() }
            }
        }
    }
}

/// Pure state tracker for Sparkle download/abort failure callbacks, testable without linking Sparkle.
public struct AppUpdateFailureTracker: Equatable, Sendable {
    public private(set) var lastFailure: AppUpdateDownloadFailure?
    private var recordedDownloadFailureInCurrentSession = false

    public init(lastFailure: AppUpdateDownloadFailure? = nil) {
        self.lastFailure = lastFailure
    }

    /// Clears stale failure state right before a manual or scheduled background update check begins.
    @discardableResult
    public mutating func willPerformUpdateCheck(_ kind: AppUpdateCheckKind) -> Bool {
        switch kind {
        case .manual, .background:
            return beginCheckOrClear()
        case .informational:
            return false
        }
    }

    @discardableResult
    public mutating func beginCheckOrClear() -> Bool {
        recordedDownloadFailureInCurrentSession = false
        guard lastFailure != nil else { return false }
        lastFailure = nil
        return true
    }

    @discardableResult
    public mutating func clearOnSuccess() -> Bool {
        beginCheckOrClear()
    }

    @discardableResult
    public mutating func recordDownloadFailure(
        version: String?,
        error: Error,
        at now: Date = Date()
    ) -> (summary: AppUpdateErrorSummary, changed: Bool) {
        let summary = AppUpdateDownloadFailure.classify(error)
        guard !summary.isCancellationOrNoUpdate else {
            return (summary, false)
        }
        let normalizedVersion = version.flatMap { $0.isEmpty ? nil : $0 }
        let failure = AppUpdateDownloadFailure(version: normalizedVersion, reason: summary.userReason, occurredAt: now)
        recordedDownloadFailureInCurrentSession = true
        let changed = lastFailure != failure
        lastFailure = failure
        return (summary, changed)
    }

    @discardableResult
    public mutating func recordAbort(
        error: Error,
        at now: Date = Date()
    ) -> (summary: AppUpdateErrorSummary, changed: Bool) {
        let summary = AppUpdateDownloadFailure.classify(error)
        if summary.isNoUpdate {
            return (summary, clearOnSuccess())
        }
        if summary.isCancellation {
            recordedDownloadFailureInCurrentSession = false
            return (summary, false)
        }
        if recordedDownloadFailureInCurrentSession, lastFailure != nil {
            recordedDownloadFailureInCurrentSession = false
            return (summary, false)
        }
        let failure = AppUpdateDownloadFailure(version: nil, reason: summary.userReason, occurredAt: now)
        let changed = lastFailure != failure
        lastFailure = failure
        return (summary, changed)
    }
}

/// Immutable UI projection for the Preferences → cchouse row and snapshots.
public struct AppUpdatePresentation: Equatable, Sendable {
    public var availability: AppUpdateAvailability
    public var canCheckForUpdates: Bool
    public var automaticallyChecksForUpdates: Bool
    public var automaticallyDownloadsUpdates: Bool
    public var pendingReminderVersion: String?
    public var deferredStatusMessage: String?
    public var lastDownloadFailure: AppUpdateDownloadFailure?

    public init(availability: AppUpdateAvailability,
                canCheckForUpdates: Bool,
                automaticallyChecksForUpdates: Bool,
                automaticallyDownloadsUpdates: Bool,
                pendingReminderVersion: String? = nil,
                deferredStatusMessage: String? = nil,
                lastDownloadFailure: AppUpdateDownloadFailure? = nil) {
        self.availability = availability
        self.canCheckForUpdates = canCheckForUpdates
        self.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        self.automaticallyDownloadsUpdates = automaticallyDownloadsUpdates
        self.pendingReminderVersion = pendingReminderVersion
        self.deferredStatusMessage = deferredStatusMessage
        self.lastDownloadFailure = lastDownloadFailure
    }

    public var controlsEnabled: Bool { availability.isAvailable }
    public var autoDownloadEnabled: Bool { controlsEnabled && automaticallyChecksForUpdates }
    public var hasPendingReminder: Bool { availability.isAvailable && pendingReminderVersion != nil }

    public static let availableDefault = AppUpdatePresentation(
        availability: .available,
        canCheckForUpdates: true,
        automaticallyChecksForUpdates: true,
        automaticallyDownloadsUpdates: false
    )
}

/// Coordinates deferred relaunches and running-VM shutdown confirmations between the updater and AppModel.
@MainActor
public final class AppUpdateRelaunchCoordinator {
    public enum State: Equatable {
        case idle
        case waitingForIdle(version: String, reason: String)
        case confirmingShutdown(version: String, runningCount: Int)
        case postponedByUser(version: String)
    }

    public private(set) var state: State = .idle {
        didSet {
            if state != oldValue { onStateChange?() }
        }
    }

    /// Notice shown in Preferences when an update is waiting on active tasks to finish.
    public var deferredStatusMessage: String? {
        if case .waitingForIdle(_, let reason) = state {
            return AppUpdateRelaunchGate.deferredMessage(reason: reason)
        }
        return nil
    }

    /// Version reminded in the menu bar / Preferences after the user clicks 「稍后」.
    public var postponedReminderVersion: String? {
        if case .postponedByUser(let version) = state, !version.isEmpty { return version }
        return nil
    }

    public var hasPendingRelaunch: Bool { installHandler != nil }

    public var onStateChange: (() -> Void)?

    private let activitySnapshot: () -> AppUpdateActivitySnapshot
    private let prepareForTerminationHandler: () -> Void
    private let confirmShutdownHandler: (_ runningCount: Int, _ completion: @escaping (Bool) -> Void) -> Void
    private let showNoticeHandler: (String) -> Void
    private let isAppActive: () -> Bool
    private let observeActivityChanges: (@escaping () -> Void) -> AnyCancellable
    private var installHandler: (() -> Void)?
    private var activityCancellable: AnyCancellable?
    private var pollTimer: Timer?

    public init(activitySnapshot: @escaping () -> AppUpdateActivitySnapshot,
                prepareForTermination: @escaping () -> Void,
                confirmShutdown: @escaping (_ runningCount: Int, _ completion: @escaping (Bool) -> Void) -> Void,
                showNotice: @escaping (String) -> Void,
                isAppActive: @escaping () -> Bool = { true },
                observeActivityChanges: @escaping (@escaping () -> Void) -> AnyCancellable = { _ in AnyCancellable {} }) {
        self.activitySnapshot = activitySnapshot
        self.prepareForTerminationHandler = prepareForTermination
        self.confirmShutdownHandler = confirmShutdown
        self.showNoticeHandler = showNotice
        self.isAppActive = isAppActive
        self.observeActivityChanges = observeActivityChanges
    }

    deinit {
        pollTimer?.invalidate()
    }

    public func prepareForTermination() {
        prepareForTerminationHandler()
    }

    /// Called by `SPUUpdaterDelegate.updater(_:shouldPostponeRelaunchForUpdate:untilInvokingBlock:)`.
    /// Returns `true` to postpone relaunch until the gate allows proceeding; returns `false` to proceed now.
    public func shouldPostponeRelaunch(version: String, installHandler: @escaping () -> Void) -> Bool {
        let decision = AppUpdateRelaunchGate.evaluate(activitySnapshot())
        switch decision {
        case .allowNow:
            clearPending()
            prepareForTerminationHandler()
            return false
        case .deferUntilIdle(let reason):
            self.installHandler = installHandler
            enterWaitingForIdle(version: version, reason: reason, notifyUser: true)
            return true
        case .confirmShutdown(let runningCount):
            self.installHandler = installHandler
            enterConfirmShutdown(version: version, runningCount: runningCount)
            return true
        }
    }

    /// Re-evaluates the gate when an active operation finishes while waiting for idle.
    public func recheckIfWaiting() {
        guard case .waitingForIdle(let version, let previousReason) = state, installHandler != nil else { return }
        let decision = AppUpdateRelaunchGate.evaluate(activitySnapshot())
        switch decision {
        case .deferUntilIdle(let reason):
            if reason != previousReason {
                state = .waitingForIdle(version: version, reason: reason)
            }
        case .allowNow:
            proceedWithRelaunch()
        case .confirmShutdown(let runningCount):
            stopObserving()
            if !isAppActive() {
                // App is in the background: never steal focus with a shutdown dialog.
                // Surface a gentle reminder so the user can confirm when ready.
                state = .postponedByUser(version: version)
                return
            }
            enterConfirmShutdown(version: version, runningCount: runningCount)
        }
    }

    /// Called when the user clicks 「检查更新」 / 「查看更新」 / menu bar reminder while a relaunch is held.
    /// Returns `true` if handled locally so the caller does not start a competing Sparkle check.
    @discardableResult
    public func resumePendingRelaunchIfAny() -> Bool {
        guard installHandler != nil else { return false }
        switch state {
        case .idle:
            return false
        case .waitingForIdle(_, let reason):
            showNoticeHandler(AppUpdateRelaunchGate.deferredMessage(reason: reason))
            return true
        case .confirmingShutdown:
            return true
        case .postponedByUser(let version):
            let decision = AppUpdateRelaunchGate.evaluate(activitySnapshot())
            switch decision {
            case .allowNow:
                proceedWithRelaunch()
            case .deferUntilIdle(let reason):
                enterWaitingForIdle(version: version, reason: reason, notifyUser: true)
            case .confirmShutdown(let runningCount):
                enterConfirmShutdown(version: version, runningCount: runningCount)
            }
            return true
        }
    }

    /// Clears held relaunch state when Sparkle ends its update session.
    public func cancelSession() {
        clearPending()
    }

    private func enterWaitingForIdle(version: String, reason: String, notifyUser: Bool) {
        state = .waitingForIdle(version: version, reason: reason)
        if notifyUser {
            showNoticeHandler(AppUpdateRelaunchGate.deferredMessage(reason: reason))
        }
        startObserving()
    }

    private func enterConfirmShutdown(version: String, runningCount: Int) {
        stopObserving()
        state = .confirmingShutdown(version: version, runningCount: runningCount)
        confirmShutdownHandler(runningCount) { [weak self] confirmed in
            guard let self else { return }
            guard case .confirmingShutdown(let currentVersion, _) = self.state, self.installHandler != nil else { return }
            if !confirmed {
                self.state = .postponedByUser(version: currentVersion)
                return
            }
            let recheck = AppUpdateRelaunchGate.evaluate(self.activitySnapshot())
            switch recheck {
            case .deferUntilIdle(let reason):
                self.enterWaitingForIdle(version: currentVersion, reason: reason, notifyUser: true)
            case .allowNow, .confirmShutdown:
                self.proceedWithRelaunch()
            }
        }
    }

    private func proceedWithRelaunch() {
        guard let handler = installHandler else {
            clearPending()
            return
        }
        clearPending()
        prepareForTerminationHandler()
        handler()
    }

    private func startObserving() {
        stopObserving()
        activityCancellable = observeActivityChanges { [weak self] in
            self?.recheckIfWaiting()
        }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.recheckIfWaiting() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopObserving() {
        activityCancellable?.cancel()
        activityCancellable = nil
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func clearPending() {
        stopObserving()
        installHandler = nil
        state = .idle
    }
}

/// Context passed from `AppDelegate` into the concrete updater (`SparkleUpdater`) so it stays decoupled
/// from `AppModel` internals while reading foreground/modal state and showing notices.
@MainActor
public struct AppUpdaterHost {
    public var isAppActive: () -> Bool
    public var hasVisibleWindow: () -> Bool
    public var hasBlockingModal: () -> Bool
    public var activateIfAllowed: () -> Void
    public var showNotice: (String) -> Void
    public var relaunchCoordinator: AppUpdateRelaunchCoordinator

    public init(isAppActive: @escaping () -> Bool,
                hasVisibleWindow: @escaping () -> Bool,
                hasBlockingModal: @escaping () -> Bool,
                activateIfAllowed: @escaping () -> Void,
                showNotice: @escaping (String) -> Void,
                relaunchCoordinator: AppUpdateRelaunchCoordinator) {
        self.isAppActive = isAppActive
        self.hasVisibleWindow = hasVisibleWindow
        self.hasBlockingModal = hasBlockingModal
        self.activateIfAllowed = activateIfAllowed
        self.showNotice = showNotice
        self.relaunchCoordinator = relaunchCoordinator
    }
}

/// Abstract updater interface used by `CCHouseKit` (UI, menus, tests). Sparkle conforms to this protocol
/// exclusively inside the `cchouse` executable target.
@MainActor
public protocol AppUpdating: AnyObject {
    var availability: AppUpdateAvailability { get }
    var canCheckForUpdates: Bool { get }
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    /// Non-nil when a scheduled update was deferred to a gentle reminder or postponed by user.
    var pendingReminderVersion: String? { get }
    /// Non-nil while an update relaunch is waiting on active tasks to finish.
    var deferredStatusMessage: String? { get }
    /// Non-nil after the last update check or download failed, until a new check succeeds or starts.
    var lastDownloadFailure: AppUpdateDownloadFailure? { get }
    /// Fires on the main actor whenever updater state visible to UI/menus changes.
    var stateDidChange: AnyPublisher<Void, Never> { get }

    func startIfEligible(host: AppUpdaterHost)
    func checkForUpdates()
    func openPendingReminder()
    func openReleasePage()
    func openDownloadPage()
}

public extension AppUpdating {
    var lastDownloadFailure: AppUpdateDownloadFailure? { nil }

    var presentation: AppUpdatePresentation {
        AppUpdatePresentation(
            availability: availability,
            canCheckForUpdates: canCheckForUpdates,
            automaticallyChecksForUpdates: automaticallyChecksForUpdates,
            automaticallyDownloadsUpdates: automaticallyDownloadsUpdates,
            pendingReminderVersion: pendingReminderVersion,
            deferredStatusMessage: deferredStatusMessage,
            lastDownloadFailure: lastDownloadFailure
        )
    }

    func openReleasePage() {
        MaintenanceCenter.openReleasePage()
    }

    func openDownloadPage() {
        MaintenanceCenter.openDownloadPage()
    }
}

/// Non-Sparkle fallback updater used in unit tests and suppressed environments.
@MainActor
public final class DisabledAppUpdater: AppUpdating {
    public let availability: AppUpdateAvailability
    public var canCheckForUpdates: Bool { false }
    public var automaticallyChecksForUpdates: Bool {
        get { false }
        set {}
    }
    public var automaticallyDownloadsUpdates: Bool {
        get { false }
        set {}
    }
    public var pendingReminderVersion: String? { nil }
    public var deferredStatusMessage: String? { nil }
    public var lastDownloadFailure: AppUpdateDownloadFailure? { nil }
    public private(set) var lastUnavailableNotice: String?

    private let subject = PassthroughSubject<Void, Never>()
    public var stateDidChange: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }
    private var showNotice: ((String) -> Void)?

    public init(availability: AppUpdateAvailability = .unavailable(.devBuild)) {
        self.availability = availability
    }

    public func startIfEligible(host: AppUpdaterHost) {
        showNotice = host.showNotice
    }

    public func checkForUpdates() {
        guard case .unavailable(let suppression) = availability else { return }
        lastUnavailableNotice = suppression.notice
        showNotice?(suppression.notice)
        subject.send()
    }

    public func openPendingReminder() {
        checkForUpdates()
    }
}

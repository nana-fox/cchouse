import AppKit
import CCHCore
import Foundation
import Network

/// 偏好设置 → 导出诊断包 / 磁盘占用 / 官方发布页兜底, and the host network watcher.
/// In-app updates are managed separately by `AppUpdating` (Sparkle 2 in production builds only).
@MainActor
final class MaintenanceCenter: ObservableObject {
    @Published private(set) var usage: DiskReport?
    @Published private(set) var exporting = false

    private let paths: CCHPaths

    init(paths: CCHPaths) { self.paths = paths }

    static var appVersion: String { (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "开发版" }
    static var appBuild: String { (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0" }

    // MARK: 官方发布页与问题反馈

    nonisolated static let repo = "nana-fox/cchouse"
    nonisolated static let releasesPageURL = URL(string: "https://github.com/\(repo)/releases/latest")!
    nonisolated static let websiteURL = URL(string: "https://cchouse.app/")!
    private nonisolated static let releasesPath = ["/"] + repo.split(separator: "/").map(String.init) + ["releases"]

    /// A dev build is not a release: updates are suppressed by `AppUpdateSuppression.devBuild`.
    nonisolated static let devUpdateNotice = AppUpdateSuppression.devBuild.notice

    nonisolated static func isOfficialReleasePage(_ url: URL) -> Bool {
        guard url.scheme == "https", url.host?.lowercased() == "github.com",
              url.user == nil, url.password == nil, url.port == nil else { return false }
        let parts = url.pathComponents
        return parts.starts(with: releasesPath) && !parts.contains("..") && !parts.contains(".")
    }

    nonisolated static func isOfficialDownloadPage(_ url: URL) -> Bool {
        guard url.scheme == "https", url.host?.lowercased() == "cchouse.app",
              url.user == nil, url.password == nil, url.port == nil else { return false }
        let parts = url.pathComponents
        return !parts.contains("..") && !parts.contains(".")
    }

    static func openReleasePage(_ url: URL = releasesPageURL) {
        guard isOfficialReleasePage(url) else { return }
        NSWorkspace.shared.open(url)
    }

    static func openDownloadPage(_ url: URL = websiteURL) {
        guard isOfficialDownloadPage(url) else { return }
        NSWorkspace.shared.open(url)
    }

    func openReleasePage(_ url: URL = releasesPageURL) {
        Self.openReleasePage(url)
    }

    nonisolated static func reportIssueURL(runtimeVersion: String?, appVersion: String, appBuild: String) -> URL {
        // A manifest version can be arbitrary text. Accept whole version fields before redacting
        // the body, since the diagnostics redactor intentionally preserves some local addresses.
        func validated(_ value: String, pattern: String) -> String {
            value.range(of: pattern, options: .regularExpression) == nil ? "未知" : value
        }
        let releaseVersion = #"[0-9]{1,3}(?:\.[0-9]{1,3}){2}(?:-(?:alpha|beta|preview|rc)(?:\.[0-9]{1,3})?)?"#
        let app = appVersion == "开发版" ? "开发版" : validated(appVersion, pattern: #"\Av?\#(releaseVersion)\z"#)
        let build = validated(appBuild, pattern: #"\A[0-9]{1,4}(?:\.[0-9]{1,2}){0,2}\z"#)
        let runtime = runtimeVersion.map {
            validated($0, pattern: #"\A(?:[0-9]{1,3}\.[0-9]{8}\.[0-9]{1,4}|v?\#(releaseVersion))\z"#)
        } ?? "未安装"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let body = """
        ### 环境信息

        - App 版本：\(app)
        - 构建号：\(build)
        - macOS 版本：\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)
        - 芯片架构：\(architecture)
        - 系统组件版本：\(runtime)

        如有需要，请通过「帮助 → 导出诊断包…」生成 ZIP，并手动附到此问题。
        """
        var url = URLComponents(string: "https://github.com/\(Self.repo)/issues/new")!
        url.queryItems = [URLQueryItem(name: "template", value: "bug_report.md"),
                          URLQueryItem(name: "body", value: Redactor().redact(body))]
        return url.url!
    }

    // MARK: 磁盘占用

    struct DiskReport: Equatable {
        var base: Int64
        var downloads: Int64
        var accounts: [(name: String, bytes: Int64)]
        var linkCopies: Int64 = 0
        var total: Int64 { base + downloads + linkCopies + accounts.reduce(0) { $0 + $1.bytes } }
        static func == (a: DiskReport, b: DiskReport) -> Bool {
            a.base == b.base && a.downloads == b.downloads && a.linkCopies == b.linkCopies && a.accounts.map(\.name) == b.accounts.map(\.name) && a.accounts.map(\.bytes) == b.accounts.map(\.bytes)
        }
    }

    func refreshUsage(accounts: [(id: AccountID, name: String)]) {
        let paths = self.paths
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let report = DiskReport(base: DiskUsage.allocatedBytes(paths.baseDir),
                                    downloads: DiskUsage.allocatedBytes(paths.downloadsDir),
                                    accounts: accounts.map { ($0.name, DiskUsage.allocatedBytes(paths.accountDir($0.id))) },
                                    linkCopies: BackupLinkDownloadStore(paths: paths).localCopies().reduce(0) {
                                        $0 + DiskUsage.allocatedBytes(paths.runDir.appendingPathComponent($1.id))
                                    })
            DispatchQueue.main.async { self?.usage = report }
        }
    }

    // MARK: 导出诊断包

    #if DEBUG
    /// Test hook to drive save-panel confirmation without presenting a real modal dialog.
    var presentDiagnosticsSavePanelForTesting: ((NSSavePanel, NSWindow?, @escaping @MainActor (NSApplication.ModalResponse, URL?) -> Void) -> Void)?
    /// Test hook invoked on main actor once the background diagnostics export completes.
    var onDiagnosticsExportFinishedForTesting: ((Result<URL, Error>) -> Void)?
    #endif

    func exportDiagnostics(
        collectAccounts: @escaping @MainActor () -> [DiagnosticsExporter.AccountState],
        secretStore: SecretStoreKind,
        window: NSWindow?
    ) {
        guard !exporting else { return }
        let panel = NSSavePanel()
        panel.title = "导出诊断包"
        panel.message = "零凭据、已脱敏：不含代理链接与密钥、真实公网 IP、邮箱和个人路径。可附到 GitHub Issue。"
        panel.prompt = "导出"
        panel.allowedContentTypes = [.zip]
        let stamp = DiagnosticsExporter.stamp(Date())
        panel.nameFieldStringValue = "cchouse-diagnostics-\(stamp).zip"
        let run: @MainActor (NSApplication.ModalResponse, URL?) -> Void = { [weak self] resp, dest in
            guard let self, resp == .OK, let dest, !self.exporting else { return }
            self.exporting = true
            let accounts = collectAccounts()
            let exporter = DiagnosticsExporter(paths: self.paths, accounts: accounts, secretStore: secretStore,
                                               appVersion: Self.appVersion, appBuild: Self.appBuild,
                                               screens: NSScreen.screens.map { ($0.backingScaleFactor, $0.frame.size) })
            DispatchQueue.global(qos: .userInitiated).async {
                let r = Result { try exporter.export(to: dest) }
                DispatchQueue.main.async {
                    self.exporting = false
                    #if DEBUG
                    self.onDiagnosticsExportFinishedForTesting?(r.map { dest })
                    #endif
                    switch r {
                    case .success: AppModel.shared?.showToast("诊断包已导出")
                    case .failure(let e): AppModel.shared?.dialog = .error(UserErrorFormatter.prefixed("导出诊断包失败", e))
                    }
                }
            }
        }
        #if DEBUG
        if let override = presentDiagnosticsSavePanelForTesting {
            override(panel, window, run)
            return
        }
        #endif
        PanelPresenter.present(panel, over: window) { resp in
            MainActor.assumeIsolated {
                run(resp, panel.url)
            }
        }
    }
}

/// Why the host network path was invalidated for fixed-node accounts.
enum HostOutageReason: Equatable, Sendable {
    case network
    case sleep
}

/// One classified host path event, numbered by the watcher (#135).
struct HostPathChange: Sendable {
    /// Strictly increasing per watcher; a recovery or connection bound to an older epoch is stale.
    let epoch: UInt64
    /// False while the Mac has no usable path (after a loss, until it is restored).
    let usable: Bool
    /// A switch or loss: the old authorization must be revoked now.
    let revokes: Bool
}

/// Watches the Mac's network path (interface or gateway changes and loss of connectivity).
///
/// Threading (#135): classification, the recovery debounce and `pathChanged` all run on the private
/// serial `cchouse.netwatch` queue and never wait for the main actor, so a blocked main thread cannot
/// delay revocation past the ≤1 s floor. The main-actor `pathActions` then reconcile account state,
/// posted from that queue in event order; none of them runs once `stop()` has returned.
final class HostNetworkWatcher: @unchecked Sendable {
    struct PathActions {
        let invalidate: @MainActor (NetworkChangeFilter.Signature, HostOutageReason) -> Void
        var restored: @MainActor (NetworkChangeFilter.Signature) -> Void = { _ in }
        /// Gets the host epoch the debounced path belongs to, for the runtime to bind its recovery to.
        let recover: @MainActor (NetworkChangeFilter.Signature, UInt64) -> Void

        init(invalidate: @escaping @MainActor (NetworkChangeFilter.Signature) -> Void,
             restored: @escaping @MainActor (NetworkChangeFilter.Signature) -> Void = { _ in },
             recover: @escaping @MainActor (NetworkChangeFilter.Signature) -> Void) {
            self.init(invalidateWithReason: { sig, _ in invalidate(sig) }, restored: restored,
                      recoverAtEpoch: { sig, _ in recover(sig) })
        }

        init(invalidate: @escaping @MainActor (NetworkChangeFilter.Signature) -> Void,
             restored: @escaping @MainActor (NetworkChangeFilter.Signature) -> Void = { _ in },
             recoverAtEpoch: @escaping @MainActor (NetworkChangeFilter.Signature, UInt64) -> Void) {
            self.init(invalidateWithReason: { sig, _ in invalidate(sig) }, restored: restored,
                      recoverAtEpoch: recoverAtEpoch)
        }

        init(invalidateWithReason: @escaping @MainActor (NetworkChangeFilter.Signature, HostOutageReason) -> Void,
             restored: @escaping @MainActor (NetworkChangeFilter.Signature) -> Void = { _ in },
             recoverAtEpoch: @escaping @MainActor (NetworkChangeFilter.Signature, UInt64) -> Void) {
            self.invalidate = invalidateWithReason
            self.restored = restored
            self.recover = recoverAtEpoch
        }
    }

    private let queue = DispatchQueue(label: "cchouse.netwatch")
    private let monitor = NWPathMonitor()
    private let debounce: TimeInterval
    private let currentPathOverride: (@Sendable () -> NetworkChangeFilter.Signature)?
    private let pathActions: PathActions
    private let pathChanged: @Sendable (HostPathChange) -> Void
    // Owned by `queue`.
    private var filter = NetworkChangeFilter()
    private var pending: DispatchWorkItem?
    private var sleepGated = false
    // Written on `queue` (epoch) or by `stop()`, read from both sides.
    private let lock = NSLock()
    private var stopped = false
    private var epoch: UInt64 = 0

    /// `pathChanged` runs on the watcher queue for every switch, loss or restoration, before the
    /// main-actor path actions.
    init(debounce: TimeInterval = 2,
         currentPath: (@Sendable () -> NetworkChangeFilter.Signature)? = nil,
         pathChanged: @escaping @Sendable (HostPathChange) -> Void = { _ in },
         pathActions: PathActions) {
        self.debounce = debounce
        self.currentPathOverride = currentPath
        self.pathChanged = pathChanged
        self.pathActions = pathActions
    }

    private static func signature(for path: NWPath) -> NetworkChangeFilter.Signature {
        NetworkChangeFilter.Signature(satisfied: path.status == .satisfied,
                                      interfaces: path.availableInterfaces.map(\.name),
                                      gateways: path.gateways)
    }

    private func currentPathSignature() -> NetworkChangeFilter.Signature {
        if let currentPathOverride { return currentPathOverride() }
        return Self.signature(for: monitor.currentPath)
    }

    @MainActor
    func start() {
        guard !isStopped, currentPathOverride == nil else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            // Already on `queue`: classify in place so a due recovery cannot overtake this update.
            self?.receive(Self.signature(for: path))
        }
        monitor.start(queue: queue)
    }

    /// Path update entry from any thread: revokes on the watcher queue, then reconciles on the main actor.
    func handlePathUpdate(_ sig: NetworkChangeFilter.Signature) {
        queue.async { [self] in receive(sig) }
    }

    /// Synchronous entry: the same classification and revocation, then reconciliation inline.
    @MainActor
    func observe(_ sig: NetworkChangeFilter.Signature) {
        guard let transition = queue.sync(execute: { classify(sig) }) else { return }
        reconcile(transition, sig, reason: .network)
    }

    /// System is about to sleep: gate the host path with a synthetic `.lost` transition on `queue`
    /// so authorization is revoked and `gateway.pause()` is queued before sleep.
    @MainActor
    func hostWillSleep() {
        let offline = NetworkChangeFilter.Signature(satisfied: false, interfaces: [])
        let transition: NetworkChangeFilter.Transition? = queue.sync {
            guard !isStopped else { return nil }
            sleepGated = true
            return classify(offline, reason: .sleep, forceLost: true)
        }
        if let transition {
            reconcile(transition, offline, reason: .sleep)
        }
    }

    /// System woke from sleep: if `hostWillSleep()` was missed (e.g. forced sleep), inject a
    /// synthetic `.lost` transition first to revoke existing flows; then clear `sleepGated` and
    /// classify the current path so usable paths debounce and verify exit IP before re-arming.
    @MainActor
    func hostDidWake() {
        let offline = NetworkChangeFilter.Signature(satisfied: false, interfaces: [])
        let outcome: (syntheticLoss: NetworkChangeFilter.Transition?,
                      wakeTransition: NetworkChangeFilter.Transition?,
                      wakeSig: NetworkChangeFilter.Signature)? = queue.sync {
            guard !isStopped else { return nil }
            var syntheticLoss: NetworkChangeFilter.Transition?
            if !sleepGated {
                syntheticLoss = classify(offline, reason: .sleep, forceLost: true)
            }
            sleepGated = false
            let current = currentPathSignature()
            let wakeTransition = classify(current, reason: .sleep)
            return (syntheticLoss, wakeTransition, current)
        }
        guard let outcome else { return }
        if let loss = outcome.syntheticLoss {
            reconcile(loss, offline, reason: .sleep)
        }
        if let wake = outcome.wakeTransition {
            reconcile(wake, outcome.wakeSig, reason: .sleep)
        } else if !outcome.wakeSig.satisfied, !isStopped {
            pathActions.invalidate(outcome.wakeSig, .network)
        }
    }

    /// After return no queued path update, posted reconciliation or pending recovery acts any more.
    @MainActor
    func stop() {
        lock.withLock { stopped = true }
        monitor.cancel()
        // The watcher queue never waits for the main thread, so this barrier cannot deadlock.
        queue.sync { cancelPendingRecovery() }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func receive(_ sig: NetworkChangeFilter.Signature) {
        guard let transition = classify(sig) else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.reconcile(transition, sig, reason: .network) } }
    }

    /// On `queue`. Nil once stopped (a path update can already be queued when the monitor is cancelled).
    private func classify(_ sig: NetworkChangeFilter.Signature,
                          reason: HostOutageReason = .network,
                          forceLost: Bool = false) -> NetworkChangeFilter.Transition? {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isStopped else { return nil }
        // While sleep-gated, suppress monitor updates so dark wake / pre-sleep path churn cannot
        // re-arm recovery before `hostDidWake()` re-evaluates the current path.
        if sleepGated && reason == .network { return nil }
        let transition = forceLost ? filter.forceLost(to: sig) : filter.transition(to: sig)
        guard transition != .unchanged else { return nil }
        if transition == .restored { sleepGated = false }
        // Every event supersedes earlier recoveries, even when it revokes nothing new (switch → loss).
        let nextEpoch = lock.withLock { () -> UInt64 in
            self.epoch &+= 1
            return self.epoch
        }
        pathChanged(HostPathChange(epoch: nextEpoch, usable: transition != .lost, revokes: transition != .restored))
        if transition == .lost {
            cancelPendingRecovery()
        } else {
            scheduleRecovery(for: sig, epoch: nextEpoch)
        }
        return transition
    }

    @MainActor
    private func reconcile(_ transition: NetworkChangeFilter.Transition,
                           _ sig: NetworkChangeFilter.Signature,
                           reason: HostOutageReason) {
        guard !isStopped else { return }
        switch transition {
        case .unchanged: break
        case .lost, .switched: pathActions.invalidate(sig, reason)
        case .restored: pathActions.restored(sig)
        }
    }

    private func cancelPendingRecovery() {
        pending?.cancel()
        pending = nil
    }

    private func scheduleRecovery(for sig: NetworkChangeFilter.Signature, epoch: UInt64) {
        cancelPendingRecovery()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            // A later event or stop before the main actor supersedes this recovery. One that lands after
            // this check is caught by the runtime, which binds the recovery to `epoch` under its own lock.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.lock.withLock({ !self.stopped && self.epoch == epoch }) else { return }
                    self.pathActions.recover(sig, epoch)
                }
            }
        }
        pending = work
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }
}

/// Classifies changes after the first path observation establishes the baseline.
struct NetworkChangeFilter {
    struct Signature: Equatable, Sendable {
        var satisfied: Bool
        let interfaces: [String]
        let gateways: Set<NWEndpoint>

        init(satisfied: Bool, interfaces: [String], gateways: [NWEndpoint] = []) {
            self.satisfied = satisfied
            self.interfaces = Array(Set(interfaces)).sorted()
            self.gateways = Set(gateways)
        }
    }

    enum Transition: Sendable { case unchanged, lost, switched, restored }

    private var last: Signature?

    mutating func transition(to sig: Signature) -> Transition {
        defer { last = sig }
        guard let last else { return .unchanged }
        if !sig.satisfied { return last.satisfied ? .lost : .unchanged }
        if !last.satisfied { return .restored }
        return last == sig ? .unchanged : .switched
    }

    /// Synthetic loss (e.g. system sleep): revokes even before the first path observation has
    /// established a baseline, while remaining idempotent if the path is already unsatisfied.
    mutating func forceLost(to sig: Signature) -> Transition {
        let wasUnsatisfied = (last?.satisfied == false)
        last = sig
        return wasUnsatisfied ? .unchanged : .lost
    }
}

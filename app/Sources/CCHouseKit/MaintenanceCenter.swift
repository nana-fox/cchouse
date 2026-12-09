import AppKit
import CCHCore
import Foundation
import Network

/// 偏好设置 → 检查更新 / 导出诊断包 / 磁盘占用, and the host network watcher.
/// Nothing here talks to the network on its own: the only request is the user's 「检查更新」 click.
@MainActor
final class MaintenanceCenter: ObservableObject {
    @Published private(set) var update: UpdateChecker.State = .idle
    @Published private(set) var usage: DiskReport?
    @Published private(set) var exporting = false

    private let paths: CCHPaths

    init(paths: CCHPaths) { self.paths = paths }

    static var appVersion: String { (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "开发版" }
    static var appBuild: String { (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0" }

    // MARK: 检查更新 (manual only)

    /// A dev build is not a release: comparing its `X.Y.Z-dev` with GitHub would be wrong either way.
    nonisolated static let devUpdateNotice = "开发版不检查更新"

    func checkForUpdates(dev: Bool = DevBuild.current) {
        guard update != .checking else { return }
        if dev { update = .failed(Self.devUpdateNotice); return }
        update = .checking
        let current = Self.appVersion
        UpdateChecker.fetchLatest(current: current) { [weak self] state in
            DispatchQueue.main.async {
                self?.update = state
            }
        }
    }

    func openReleasePage(_ url: URL) {
        guard UpdateChecker.isOfficialPage(url) else { return }
        NSWorkspace.shared.open(url)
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
        - 运行环境版本：\(runtime)

        如有需要，请通过「帮助 → 导出诊断包…」生成 ZIP，并手动附到此问题。
        """
        var url = URLComponents(string: "https://github.com/\(UpdateChecker.repo)/issues/new")!
        url.queryItems = [URLQueryItem(name: "template", value: "bug_report.md"),
                          URLQueryItem(name: "body", value: Redactor().redact(body))]
        return url.url!
    }

    // MARK: 磁盘占用

    struct DiskReport: Equatable {
        var base: Int64
        var downloads: Int64
        var accounts: [(name: String, bytes: Int64)]
        var total: Int64 { base + downloads + accounts.reduce(0) { $0 + $1.bytes } }
        static func == (a: DiskReport, b: DiskReport) -> Bool {
            a.base == b.base && a.downloads == b.downloads && a.accounts.map(\.name) == b.accounts.map(\.name) && a.accounts.map(\.bytes) == b.accounts.map(\.bytes)
        }
    }

    func refreshUsage(accounts: [(id: AccountID, name: String)]) {
        let paths = self.paths
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let report = DiskReport(base: DiskUsage.allocatedBytes(paths.baseDir),
                                    downloads: DiskUsage.allocatedBytes(paths.downloadsDir),
                                    accounts: accounts.map { ($0.name, DiskUsage.allocatedBytes(paths.accountDir($0.id))) })
            DispatchQueue.main.async { self?.usage = report }
        }
    }

    // MARK: 导出诊断包

    func exportDiagnostics(accounts: [DiagnosticsExporter.AccountState], secretStore: SecretStoreKind, window: NSWindow?) {
        guard !exporting else { return }
        let panel = NSSavePanel()
        panel.title = InterfaceTranslation.current("导出诊断包")
        panel.message = InterfaceTranslation.current("零凭据、已脱敏：不含代理链接与密钥、真实公网 IP、邮箱和个人路径。可附到 GitHub Issue。")
        panel.prompt = InterfaceTranslation.current("导出")
        panel.allowedContentTypes = [.zip]
        let stamp = DiagnosticsExporter.stamp(Date())
        panel.nameFieldStringValue = "cchouse-diagnostics-\(stamp).zip"
        let run: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self, resp == .OK, let dest = panel.url else { return }
            self.exporting = true
            let exporter = DiagnosticsExporter(paths: self.paths, accounts: accounts, secretStore: secretStore,
                                               appVersion: Self.appVersion, appBuild: Self.appBuild,
                                               screens: NSScreen.screens.map { ($0.backingScaleFactor, $0.frame.size) })
            DispatchQueue.global(qos: .userInitiated).async {
                let r = Result { try exporter.export(to: dest) }
                DispatchQueue.main.async {
                    self.exporting = false
                    switch r {
                    case .success: AppModel.shared?.showToast("诊断包已导出")
                    case .failure(let e): AppModel.shared?.dialog = .error("导出诊断包失败：\(e)")
                    }
                }
            }
        }
        PanelPresenter.present(panel, over: window, completion: run)
    }
}

/// GitHub Releases `latest`, read-only, only on demand.
enum UpdateChecker {
    static let repo = "nana-fox/cchouse"
    static let latestAPI = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/\(repo)/releases/latest")!

    enum State: Equatable, Sendable {
        case idle, checking
        case upToDate(String)
        case available(version: String, page: URL)
        case rateLimited(URL, retryAfterSeconds: Int? = nil)
        case failed(String)
    }

    /// Ephemeral session (no cookies, cache or stored credentials), generic User-Agent, 15 s.
    static func fetchLatest(current: String, _ done: @escaping @Sendable (State) -> Void) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.httpShouldSetCookies = false
        var req = URLRequest(url: latestAPI)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("cchouse-update-check", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: config)
        session.dataTask(with: req) { data, resp, err in
            defer { session.finishTasksAndInvalidate() }
            done(evaluateResponse(data, response: resp, error: err, current: current))
        }.resume()
    }

    static func evaluateResponse(_ data: Data?, response: URLResponse?, error: Error?, current: String,
                                 now: Date = Date()) -> State {
        let http = response as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        if let http, code == 429 || code == 403 {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
            let delay = retryAfter.flatMap { retryDelay($0, now: now) }
            if code == 429 || http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
                || delay != nil || reportsSecondaryLimit(data) {
                let wait = retryAfter == nil ? resetDelay(http, now: now) : delay
                return .rateLimited(releasesPageURL, retryAfterSeconds: wait.flatMap { $0 > 0 ? $0 : nil })
            }
        }
        if let error { return .failed("检查失败：\(error.localizedDescription)") }
        guard code == 200, let data else {
            let reason = code == 404 ? "还没有正式发布的版本" : "GitHub 返回 HTTP \(code)"
            return .failed("检查失败：\(reason)")
        }
        return evaluate(data, current: current)
    }

    private static func reportsSecondaryLimit(_ data: Data?) -> Bool {
        guard let data, let body = String(data: data, encoding: .utf8)?.lowercased() else { return false }
        return body.contains("secondary rate limit") || body.contains("abuse detection")
    }

    private static func retryDelay(_ header: String, now: Date) -> Int? {
        let value = header.trimmingCharacters(in: .whitespaces)
        if value.utf8.allSatisfy({ (48...57).contains($0) }) { return Int(value) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: value), formatter.string(from: date) == value else { return nil }
        return Int(exactly: max(0, date.timeIntervalSince(now).rounded(.up)))
    }

    private static func resetDelay(_ response: HTTPURLResponse, now: Date) -> Int? {
        guard let value = response.value(forHTTPHeaderField: "X-RateLimit-Reset")?.trimmingCharacters(in: .whitespaces),
              let timestamp = Int(value), timestamp > 0 else { return nil }
        let seconds = (Double(timestamp) - now.timeIntervalSince1970).rounded(.up)
        // GitHub's regular quota resets hourly. Discard implausible reset timestamps.
        guard seconds > 0, seconds <= 24 * 60 * 60 else { return nil }
        return Int(seconds)
    }

    /// `tag_name` vs the running version; the page link is only ever this repository's release page.
    static func evaluate(_ data: Data, current: String) -> State {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String, let latest = ReleaseVersion(tag) else {
            return .failed("无法解析 GitHub 返回的版本信息")
        }
        guard let mine = ReleaseVersion(current), mine < latest else { return .upToDate(latest.description) }
        let page = (obj["html_url"] as? String).flatMap(URL.init(string:)).flatMap { isOfficialPage($0) ? $0 : nil }
            ?? releasesPageURL
        return .available(version: latest.description, page: page)
    }

    static func isOfficialPage(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "github.com" && url.path.hasPrefix("/\(repo)/releases")
    }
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
        let invalidate: @MainActor (NetworkChangeFilter.Signature) -> Void
        var restored: @MainActor (NetworkChangeFilter.Signature) -> Void = { _ in }
        /// Gets the host epoch the debounced path belongs to, for the runtime to bind its recovery to.
        let recover: @MainActor (NetworkChangeFilter.Signature, UInt64) -> Void

        init(invalidate: @escaping @MainActor (NetworkChangeFilter.Signature) -> Void,
             restored: @escaping @MainActor (NetworkChangeFilter.Signature) -> Void = { _ in },
             recover: @escaping @MainActor (NetworkChangeFilter.Signature) -> Void) {
            self.init(invalidate: invalidate, restored: restored, recoverAtEpoch: { sig, _ in recover(sig) })
        }

        init(invalidate: @escaping @MainActor (NetworkChangeFilter.Signature) -> Void,
             restored: @escaping @MainActor (NetworkChangeFilter.Signature) -> Void = { _ in },
             recoverAtEpoch: @escaping @MainActor (NetworkChangeFilter.Signature, UInt64) -> Void) {
            self.invalidate = invalidate
            self.restored = restored
            self.recover = recoverAtEpoch
        }
    }

    private let queue = DispatchQueue(label: "cchouse.netwatch")
    private let monitor = NWPathMonitor()
    private let debounce: TimeInterval
    private let pathActions: PathActions
    private let pathChanged: @Sendable (HostPathChange) -> Void
    // Owned by `queue`.
    private var filter = NetworkChangeFilter()
    private var pending: DispatchWorkItem?
    // Written on `queue` (epoch) or by `stop()`, read from both sides.
    private let lock = NSLock()
    private var stopped = false
    private var epoch: UInt64 = 0

    /// `pathChanged` runs on the watcher queue for every switch, loss or restoration, before the
    /// main-actor path actions.
    init(debounce: TimeInterval = 2, pathChanged: @escaping @Sendable (HostPathChange) -> Void = { _ in },
         pathActions: PathActions) {
        self.debounce = debounce
        self.pathChanged = pathChanged
        self.pathActions = pathActions
    }

    @MainActor
    func start() {
        guard !isStopped else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            // Already on `queue`: classify in place so a due recovery cannot overtake this update.
            self?.receive(NetworkChangeFilter.Signature(satisfied: path.status == .satisfied,
                                                        interfaces: path.availableInterfaces.map(\.name),
                                                        gateways: path.gateways))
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
        reconcile(transition, sig)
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
        DispatchQueue.main.async { MainActor.assumeIsolated { self.reconcile(transition, sig) } }
    }

    /// On `queue`. Nil once stopped (a path update can already be queued when the monitor is cancelled).
    private func classify(_ sig: NetworkChangeFilter.Signature) -> NetworkChangeFilter.Transition? {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isStopped else { return nil }
        let transition = filter.transition(to: sig)
        guard transition != .unchanged else { return nil }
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
    private func reconcile(_ transition: NetworkChangeFilter.Transition, _ sig: NetworkChangeFilter.Signature) {
        guard !isStopped else { return }
        switch transition {
        case .unchanged: break
        case .lost, .switched: pathActions.invalidate(sig)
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
}

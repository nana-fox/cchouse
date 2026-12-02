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

    func checkForUpdates() {
        guard update != .checking else { return }
        update = .checking
        let current = Self.appVersion
        UpdateChecker.fetchLatest { [weak self] r in
            DispatchQueue.main.async {
                guard let self else { return }
                switch r {
                case .success(let data): self.update = UpdateChecker.evaluate(data, current: current)
                case .failure(let e): self.update = .failed("检查失败：\(e.localizedDescription)")
                }
            }
        }
    }

    func openReleasePage(_ url: URL) {
        guard UpdateChecker.isOfficialPage(url) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: 磁盘占用

    struct DiskReport: Equatable {
        var base: Int64
        var accounts: [(name: String, bytes: Int64)]
        var total: Int64 { base + accounts.reduce(0) { $0 + $1.bytes } }
        static func == (a: DiskReport, b: DiskReport) -> Bool {
            a.base == b.base && a.accounts.map(\.name) == b.accounts.map(\.name) && a.accounts.map(\.bytes) == b.accounts.map(\.bytes)
        }
    }

    func refreshUsage(accounts: [(id: AccountID, name: String)]) {
        let paths = self.paths
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let report = DiskReport(base: DiskUsage.allocatedBytes(paths.baseDir),
                                    accounts: accounts.map { ($0.name, DiskUsage.allocatedBytes(paths.accountDir($0.id))) })
            DispatchQueue.main.async { self?.usage = report }
        }
    }

    /// Shown under 「如何干净卸载」 (the data root is this instance's, e.g. an isolated CCHOUSE_HOME).
    var uninstallSteps: [String] {
        let home = NSHomeDirectory()
        let root = paths.root.path.hasPrefix(home + "/") ? "~" + paths.root.path.dropFirst(home.count) : paths.root.path
        return [
            "在 cchouse 里关闭所有账号，退出 cchouse",
            "偏好设置 →「终端命令 cch」点「移除」（或删除 ~/.local/bin/cch、/usr/local/bin/cch 软链）",
            "把「应用程序」里的 cchouse 拖到废纸篓",
            "删除数据目录 \(root)（含运行环境、全部账号磁盘与节点密钥，不可恢复）",
            "删除 ~/.cchouse（只是指向数据目录 run/ 的快捷链接）",
        ]
    }

    // MARK: 导出诊断包

    func exportDiagnostics(accounts: [DiagnosticsExporter.AccountState], secretStore: SecretStoreKind, window: NSWindow?) {
        guard !exporting else { return }
        let panel = NSSavePanel()
        panel.title = "导出诊断包"
        panel.message = "零凭据、已脱敏：不含节点链接与密钥、真实公网 IP、邮箱和个人路径。可附到 GitHub Issue。"
        panel.prompt = "导出"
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
        if let window { panel.beginSheetModal(for: window, completionHandler: run) } else { run(panel.runModal()) }
    }
}

/// GitHub Releases `latest`, read-only, only on demand.
enum UpdateChecker {
    static let repo = "nana-fox/cchouse"
    static let latestAPI = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!

    enum State: Equatable {
        case idle, checking
        case upToDate(String)
        case available(version: String, page: URL)
        case failed(String)
    }

    /// Ephemeral session (no cookies, cache or stored credentials), generic User-Agent, 15 s.
    static func fetchLatest(_ done: @escaping @Sendable (Result<Data, Error>) -> Void) {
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
            if let err { return done(.failure(err)) }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200, let data else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                return done(.failure(UpgradeMigration.Failure(code == 404 ? "还没有正式发布的版本" : "GitHub 返回 HTTP \(code)")))
            }
            done(.success(data))
        }.resume()
    }

    /// `tag_name` vs the running version; the page link is only ever this repository's release page.
    static func evaluate(_ data: Data, current: String) -> State {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String, let latest = ReleaseVersion(tag) else {
            return .failed("无法解析 GitHub 返回的版本信息")
        }
        guard let mine = ReleaseVersion(current), mine < latest else { return .upToDate(latest.description) }
        let page = (obj["html_url"] as? String).flatMap(URL.init(string:)).flatMap { isOfficialPage($0) ? $0 : nil }
            ?? URL(string: "https://github.com/\(repo)/releases/latest")!
        return .available(version: latest.description, page: page)
    }

    static func isOfficialPage(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "github.com" && url.path.hasPrefix("/\(repo)/releases")
    }
}

/// Watches the Mac's network path (Wi-Fi ↔ wired, interface up/down) and reports real changes, debounced.
@MainActor
final class HostNetworkWatcher {
    private let monitor = NWPathMonitor()
    private var filter = NetworkChangeFilter()
    private var pending: DispatchWorkItem?
    private let debounce: TimeInterval
    var onChange: (() -> Void)?

    init(debounce: TimeInterval = 2) { self.debounce = debounce }

    func start() {
        monitor.pathUpdateHandler = { [weak self] path in
            let sig = NetworkChangeFilter.Signature(satisfied: path.status == .satisfied,
                                                    interfaces: path.availableInterfaces.map(\.name))
            DispatchQueue.main.async { self?.observe(sig) }
        }
        monitor.start(queue: DispatchQueue(label: "cchouse.netwatch"))
    }

    func stop() { monitor.cancel(); pending?.cancel() }

    private func observe(_ sig: NetworkChangeFilter.Signature) {
        guard filter.shouldReconnect(after: sig) else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onChange?() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce, execute: work)
    }
}

/// Decides which path updates are worth a reconnect: the first one is the baseline; afterwards only a
/// change of the interface set (or coming back online) while the network is usable.
struct NetworkChangeFilter {
    struct Signature: Equatable {
        var satisfied: Bool
        var interfaces: [String]
    }

    private var last: Signature?

    mutating func shouldReconnect(after sig: Signature) -> Bool {
        defer { last = sig }
        guard let last else { return false }
        guard sig.satisfied else { return false }
        return !last.satisfied || last.interfaces != sig.interfaces
    }
}

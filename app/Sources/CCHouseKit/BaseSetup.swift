import AppKit
import CCHCore
import Foundation

/// 「准备运行环境」: download (https, live progress, cancel) or import, then BaseInstaller's verified swap.
@MainActor
final class BaseSetup: ObservableObject {
    enum State: Equatable {
        case idle
        case working(title: String, detail: String?, fraction: Double?)
        /// `message`: what happened and what to do, in plain words; `detail`: the technical reason (folded).
        case failed(String, detail: String?)
    }

    /// What the current work is doing (`.idle` when not working): drives the hint, the cancel button
    /// and 偏好设置 → 运行环境 while the progress sheet is closed and the work continues in the background.
    enum Phase: Equatable {
        case idle, preparing, connecting, downloading, hashing, extracting, copying, verifying, installing, cancelling

        /// Transferring bytes: a cancel keeps a resume point.
        var isDownload: Bool { self == .connecting || self == .downloading }

        /// Short status for 偏好设置 → 运行环境; nil when idle.
        var statusText: String? {
            switch self {
            case .idle: return nil
            case .preparing: return "正在准备"
            case .connecting, .downloading: return "正在下载"
            case .hashing, .verifying: return "正在校验"
            case .extracting: return "正在解压"
            case .copying: return "正在复制"
            case .installing: return "正在安装"
            case .cancelling: return "正在取消"
            }
        }

        var canCancel: Bool { self != .cancelling && self != .idle }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var phase: Phase = .idle
    /// Inert: the source is always the pinned official one. Kept only because AppModel and UXSnapshotTests
    /// (held by #66/#71) still assign them; delete with those assignments.
    var url: String { get { officialURL } set { _ = newValue } }
    var sha256: String { get { officialSHA256Value ?? "" } set { _ = newValue } }

    /// Release asset URL baked into Info.plist (`CCHBaseURL`); empty until a release exists.
    nonisolated static var defaultURL: String {
        ((Bundle.main.object(forInfoDictionaryKey: "CCHBaseURL") as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// SHA-256 of the official archive (`CCHBaseSHA256`); only meaningful together with `CCHBaseURL`.
    nonisolated static var officialSHA256: String? {
        guard !defaultURL.isEmpty else { return nil }
        return (Bundle.main.object(forInfoDictionaryKey: "CCHBaseSHA256") as? String).flatMap(BaseManifest.normalizeSHA256)
    }

    /// Legacy compatibility helper kept only for BaseInstallerTests (held by #71); BaseSetup no longer uses it.
    nonisolated static func expectedSHA256(url: String, typed: String, officialURL: String = defaultURL,
                               officialSHA: String? = officialSHA256) -> String? {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let officialSHA, !officialURL.isEmpty, u == officialURL { return officialSHA }
        return BaseManifest.normalizeSHA256(typed)
    }

    /// Approximate download size of the official archive (`CCHBaseSizeMB`), for progress display.
    nonisolated static var officialSizeMB: Int? {
        (Bundle.main.object(forInfoDictionaryKey: "CCHBaseSizeMB") as? String).flatMap { Int($0) }
            ?? Bundle.main.object(forInfoDictionaryKey: "CCHBaseSizeMB") as? Int
    }

    /// Manifest version of the official base (`CCHBaseVersion`, optional): newer than the installed one → update offer.
    nonisolated static var officialVersion: String? {
        guard !defaultURL.isEmpty else { return nil }
        return (Bundle.main.object(forInfoDictionaryKey: "CCHBaseVersion") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Shown as the first line when resuming a transfer whose already-downloaded offset is unknown (#62).
    static let confirmingResumeProgressText = "正在确认已下载进度…"

    private var officialURL: String
    private var officialSHA256Value: String?
    private var officialSizeMBValue: Int?

    private let store: AccountStore
    private let onInstalled: (BaseManifest.Release) -> Void
    private var installer: BaseInstaller?
    private var download: BaseDownload?

    init(store: AccountStore,
         officialURL: String = BaseSetup.defaultURL,
         officialSHA256: String? = BaseSetup.officialSHA256,
         officialSizeMB: Int? = BaseSetup.officialSizeMB,
         onInstalled: @escaping (BaseManifest.Release) -> Void) {
        self.store = store
        self.onInstalled = onInstalled
        let trimmedURL = officialURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.officialURL = trimmedURL
        self.officialSHA256Value = officialSHA256.flatMap(BaseManifest.normalizeSHA256)
        self.officialSizeMBValue = officialSizeMB
        downloadPaused = BaseDownloadPause.isMarked(runDir: store.paths.runDir)
    }

    /// Issue #24/#52: the user stopped the download with 「取消」 and has not started it again (kept per data
    /// root across relaunches). The setup screen then says it is paused and waits for 「继续下载」 /「重新下载」
    /// instead of starting by itself. A network error, a crash or a cancelled install is not a pause.
    @Published private(set) var downloadPaused: Bool

    private func setDownloadPaused(_ on: Bool) {
        let runDir = store.paths.runDir
        guard on || downloadPaused || BaseDownloadPause.isMarked(runDir: runDir) else { return } // nothing to clear
        // A write into the data root like any other: a refused root is reported (onLayoutRefusal) and keeps
        // both the disk and the screen as they were.
        do { try store.ensureLayout() } catch { return }
        if on {
            do { try BaseDownloadPause.mark(runDir: runDir) } catch { NSLog("cchouse: base download pause not saved: \(error)") }
        } else {
            BaseDownloadPause.clear(runDir: runDir)
        }
        if downloadPaused != on { downloadPaused = on }
    }

    /// Bumped for every download started and every discarded resume point: resume data URLSession hands
    /// back late for an older generation (a restarted or discarded transfer) is dropped, never written back.
    private(set) var downloadGeneration = 0

    var isWorking: Bool { if case .working = state { return true }; return false }

    /// 偏好设置 → 运行环境, the line under the title.
    nonisolated static func settingsSubtitle(phase: Phase, baseAvailable: Bool, baseVersion: String?) -> String {
        if !baseAvailable, let s = phase.statusText { return s }
        return baseAvailable ? (baseVersion ?? "未知版本") : "未安装"
    }

    /// 偏好设置 → 运行环境, the button that opens the runtime sheet: 进度 / 更新 / 安装, none once it is ready.
    nonisolated static func settingsButtonTitle(phase: Phase, baseAvailable: Bool, baseNeedsSetup: Bool) -> String? {
        if phase != .idle { return "进度" }
        guard baseNeedsSetup else { return nil }
        return baseAvailable ? "更新" : "安装"
    }

    private func set(_ state: State, _ phase: Phase) {
        self.state = state
        self.phase = Self.isWorking(state) ? phase : .idle
    }

    private static func isWorking(_ s: State) -> Bool { if case .working = s { return true }; return false }

    #if DEBUG
    /// Tests only, compiled out of release builds: lets one instance download from a plain-http origin on 127.0.0.1,
    /// so the real URLSession resume path runs against a local Range server. Any other http URL stays refused.
    var allowsLoopbackHTTPForTesting = false

    /// Tests only, compiled out of release builds: pins an instance's official source when Bundle.main has none.
    func configureOfficialSourceForTesting(url: String, sha256: String?, sizeMB: Int? = nil, allowLoopbackHTTP: Bool = false) {
        officialURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        officialSHA256Value = sha256.flatMap(BaseManifest.normalizeSHA256)
        officialSizeMBValue = sizeMB
        allowsLoopbackHTTPForTesting = allowLoopbackHTTP
        resumeVersion += 1
    }
    #endif

    private func allowsPlainHTTP(_ url: URL) -> Bool {
        #if DEBUG
        return allowsLoopbackHTTPForTesting && url.scheme?.lowercased() == "http" && url.host == "127.0.0.1"
        #else
        return false
        #endif
    }

    private var pinnedOfficialTarget: (url: URL, urlString: String, sha256: String)? {
        guard !officialURL.isEmpty, let pin = officialSHA256Value,
              let parsed = URL(string: officialURL), parsed.host?.isEmpty == false,
              parsed.scheme?.lowercased() == "https" || allowsPlainHTTP(parsed) else {
            return nil
        }
        return (parsed, officialURL, pin)
    }

    /// nil when the built-in official HTTPS source and its pinned SHA-256 are ready, else why download is refused.
    var downloadProblem: String? {
        if officialURL.isEmpty || officialSHA256Value == nil {
            return "这个版本没有内置官方下载地址或校验信息，请更新 cchouse"
        }
        guard let parsed = URL(string: officialURL), parsed.host?.isEmpty == false,
              parsed.scheme?.lowercased() == "https" || allowsPlainHTTP(parsed) else {
            return "仅支持 https:// 官方下载链接"
        }
        return nil
    }

    /// A saved resume point for the pinned official archive (「继续下载」), else nil.
    var resumable: BaseResume? {
        _ = resumeVersion
        guard downloadProblem == nil, let target = pinnedOfficialTarget,
              let r = BaseResume.load(runDir: store.paths.runDir),
              r.matches(url: target.urlString, expectedSHA256: target.sha256) else { return nil }
        return r
    }
    /// Bumped whenever the resume file changes (SwiftUI re-reads `resumable`).
    @Published private var resumeVersion = 0

    /// Drops the resume point (the next download starts from zero); a pause stays (the button becomes 「重新下载」).
    /// The bytes URLSession already wrote stay in its own temporary file: that directory is shared with every other
    /// process of this user and the file's name only appears in URLSession's private resume data, so nothing proves
    /// it is ours. It is never deleted here; the system reclaims it.
    func discardResume() {
        downloadGeneration += 1
        BaseResume.clear(runDir: store.paths.runDir)
        resumeVersion += 1
    }

    /// Saves resume data a transfer produced (on cancel or a network error). It may arrive after cancel()
    /// returned and is still kept then, unless a newer download started or the point was discarded meanwhile.
    func resumeDataArrived(_ point: BaseResume, generation: Int) {
        guard generation == downloadGeneration else { return }
        do { try point.save(runDir: store.paths.runDir) } catch { NSLog("cchouse: base resume point not saved: \(error)") }
        resumeVersion += 1
    }

    /// Download the pinned official archive from the start, or (`resume`) continue from the saved point.
    func startDownload(resume: Bool = true) {
        guard !isWorking, downloadProblem == nil, let target = pinnedOfficialTarget else { return }
        let urlString = target.urlString
        let remote = target.url
        let expected = target.sha256
        let runDir = store.paths.runDir
        let saved = resume ? resumable : nil
        if saved == nil { discardResume() }
        setDownloadPaused(false)
        downloadGeneration += 1
        let generation = downloadGeneration
        let dest = runDir.appendingPathComponent(BaseInstaller.downloadPrefix + UUID().uuidString + ".part")
        let estimatedTotal = officialSizeMBValue
            .flatMap { Int64(exactly: Double($0) * Double(1 << 20)) }
            .flatMap { $0 > 0 ? $0 : nil }
        let initialTitle: String
        let initialDetail: String
        if let saved {
            initialTitle = "正在继续下载…"
            if let resumedBytes = saved.receivedBytes, resumedBytes > 0 {
                initialDetail = DownloadProgress.detail(received: resumedBytes, total: estimatedTotal, bytesPerSecond: 0)
            } else {
                initialDetail = Self.confirmingResumeProgressText
            }
        } else {
            initialTitle = "正在连接…"
            initialDetail = DownloadProgress.detail(received: 0, total: estimatedTotal, bytesPerSecond: 0)
        }
        set(.working(title: initialTitle, detail: initialDetail, fraction: nil), .connecting)
        let dl = BaseDownload(url: remote, destination: dest)
        download = dl
        let onResume: (Data, Int64?) -> Void = { [weak self] data, receivedBytes in
            let point = BaseResume(url: urlString, expectedSHA256: expected, resumeData: data,
                                   receivedBytes: receivedBytes)
            DispatchQueue.main.async {
                guard let self else {
                    do { try point.save(runDir: runDir) } catch { NSLog("cchouse: base resume point not saved: \(error)") }
                    return
                }
                self.resumeDataArrived(point, generation: generation)
            }
        }
        dl.start(resumeData: saved?.resumeData, progress: { [weak self] received, total, speed in
            DispatchQueue.main.async {
                guard let self, self.download === dl else { return }
                let detail = DownloadProgress.detail(received: received, total: total ?? estimatedTotal, bytesPerSecond: speed)
                let fraction = total.map { min(1, Double(received) / Double($0)) }
                self.set(.working(title: "正在下载运行环境", detail: detail, fraction: fraction), .downloading)
            }
        }, onResumeData: onResume, completion: { [weak self] result in
            DispatchQueue.main.async {
                self?.transferSettled(dl)
                guard let self, self.download === dl else { try? FileManager.default.removeItem(at: dest); return }
                self.download = nil
                switch result {
                case .success(let file):
                    self.discardResume() // the bytes are complete; the hash-first install decides from here
                    self.install(cleanup: file) { inst, progress in try inst.installArchive(file, expectedSHA256: expected, progress: progress) }
                case .failure(let e):
                    try? FileManager.default.removeItem(at: dest)
                    self.set((e as? BaseInstaller.Failure) == .cancelled ? .idle
                        : Self.failure(e, resumable: self.resumable != nil), .idle)
                }
            }
        })
    }

    /// NSOpenPanel: an official `.tar.zst` (or `.tar`) archive file matching the app's pinned SHA-256.
    func chooseImport() {
        guard !isWorking else { return }
        let panel = NSOpenPanel()
        panel.title = "导入官方运行环境"
        panel.message = "选择已下载的官方运行环境压缩包（.tar.zst）"
        panel.prompt = "导入"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        importItem(picked)
    }

    func importItem(_ picked: URL) {
        guard !isWorking else { return }
        guard let pin = officialSHA256Value else {
            set(.failed("当前版本未配置官方运行环境校验信息，无法导入离线文件。请更新 cchouse。", detail: nil), .idle); return
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: picked.path, isDirectory: &isDir) else {
            set(.failed("找不到所选文件，请重新选择。", detail: nil), .idle); return
        }
        if isDir.boolValue {
            set(.failed("不再支持导入文件夹：请选择已下载的官方运行环境压缩包（.tar.zst）。", detail: nil), .idle); return
        }
        set(.working(title: "正在准备…", detail: picked.lastPathComponent, fraction: nil), .preparing)
        // BaseInstaller hashes the file against the pin before zstd / tar see it, hashes it again while
        // extracting (a file swapped in between is caught) and only then commits.
        install(cleanup: nil) { inst, progress in try inst.installArchive(picked, expectedSHA256: pin, progress: progress) }
    }

    /// A download stops with a resume point (「继续下载」) and stays paused; an install is rolled back completely.
    func cancel() {
        // Recorded right away: while connecting there may never be a resume point.
        if let download {
            setDownloadPaused(true)
            unsettled.insert(ObjectIdentifier(download))
        }
        download?.cancel() // its completion is then ignored (download === nil); the resume point arrives via onResumeData
        download = nil
        if let installer {
            installer.cancel() // the install task reports back and returns to idle; nothing is kept
            set(.working(title: "正在取消…", detail: nil, fraction: nil), .cancelling)
        } else {
            set(.idle, .idle)
        }
    }

    /// Cancelled transfers whose completion has not come back yet: their resume data may still be on its way.
    private var unsettled: Set<ObjectIdentifier> = []
    private var settleWaiters: [UUID: () -> Void] = [:]

    private func transferSettled(_ dl: BaseDownload) {
        unsettled.remove(ObjectIdentifier(dl))
        guard unsettled.isEmpty else { return }
        let waiters = settleWaiters.values
        settleWaiters.removeAll()
        waiters.forEach { $0() }
    }

    /// Quit: lets a just-cancelled transfer write its resume point first (「继续下载」 on the next launch), but never
    /// waits longer than `timeout`. Runs `done` synchronously when nothing is pending.
    func whenCancelledTransfersSettle(timeout: TimeInterval = 1, _ done: @escaping () -> Void) {
        guard !unsettled.isEmpty else { return done() }
        let id = UUID()
        settleWaiters[id] = done
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            MainActor.assumeIsolated {
                guard let waiter = self?.settleWaiters.removeValue(forKey: id) else { return }
                NSLog("cchouse: quit without the cancelled download's resume point (timed out)")
                waiter()
            }
        }
    }

    func dismissError() { if case .failed = state { set(.idle, .idle) } }

    private func install(cleanup: URL?, _ work: @escaping @Sendable (BaseInstaller, @escaping (BaseInstaller.Step) -> Void) throws -> BaseManifest.Release) {
        let inst = BaseInstaller(store: store)
        installer = inst
        let progress: (BaseInstaller.Step) -> Void = { [weak self] step in
            DispatchQueue.main.async {
                guard let self, self.installer === inst, !inst.isCancelled else { return }
                self.set(Self.describe(step), Self.phase(of: step))
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try work(inst, progress) }
            if let cleanup { try? FileManager.default.removeItem(at: cleanup) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.installer === inst else { return }
                self.installer = nil
                switch result {
                case .success(let release):
                    self.setDownloadPaused(false)
                    self.set(.idle, .idle)
                    self.onInstalled(release)
                case .failure(let e):
                    self.set((e as? BaseInstaller.Failure) == .cancelled ? .idle : Self.failure(e, resumable: false), .idle)
                }
            }
        }
    }

    static func describe(_ step: BaseInstaller.Step) -> State {
        switch step {
        case .hashing(let f): return .working(title: "正在校验下载的文件", detail: "\(Int(f * 100))%", fraction: f)
        case .extracting(let f): return .working(title: "正在解压运行环境", detail: "\(Int(f * 100))%", fraction: f)
        case .copying: return .working(title: "正在复制运行环境", detail: nil, fraction: nil)
        case .verifying(let f): return .working(title: "正在校验完整性", detail: "\(Int(f * 100))%", fraction: f)
        case .installing: return .working(title: "正在安装…", detail: nil, fraction: 1)
        }
    }

    static func phase(of step: BaseInstaller.Step) -> Phase {
        switch step {
        case .hashing: return .hashing
        case .extracting: return .extracting
        case .copying: return .copying
        case .verifying: return .verifying
        case .installing: return .installing
        }
    }

    private static let alternateSourceHint = "在「其他来源」里使用「从文件导入…」导入已下载的官方运行环境文件。"

    /// A download / install error as the user should read it: what happened and what to do next.
    /// The original text (hashes, errno, URL error) stays available as `detail`.
    static func failure(_ error: Error, resumable: Bool) -> State {
        let raw = "\(error)"
        let resume = resumable ? "可点「继续下载」从断点接着下载。" : "请重试。"
        switch error as? BaseDownload.Failure {
        case .download(let ns)?:
            return .failed(friendly(ns, resume: resume), detail: raw)
        case .http(let code)?:
            let msg = code == 404 || code == 410 ? "下载地址已失效（HTTP \(code)）。请更新 cchouse；也可\(alternateSourceHint)"
                : "下载服务器暂时不可用（HTTP \(code)）。\(resume)"
            return .failed(msg, detail: nil)
        case .insecureRedirect?:
            return .failed("下载地址跳转到了不安全的地址（非 HTTPS），已停止下载，没有做任何改动。可稍后重试；也可\(alternateSourceHint)", detail: raw)
        case nil:
            break
        }
        if raw.contains("SHA-256 不匹配") {
            return .failed("下载的文件没有通过校验（可能损坏或被篡改），已丢弃，没有做任何改动。请重新下载。", detail: raw)
        }
        if raw.contains("磁盘空间不足") { return .failed("磁盘空间不足：准备运行环境至少需要 3 GB 可用空间。清理后再试。", detail: nil) }
        if raw.contains("这不是运行环境") || raw.contains("不支持的运行环境格式") || raw.contains("manifest") || raw.contains("校验失败") {
            return .failed("所选文件不是可用的 cchouse 运行环境，或文件已损坏。没有做任何改动。", detail: raw)
        }
        return .failed("准备运行环境没有完成，现有数据未被改动。\(resume)", detail: raw)
    }

    static func friendly(_ ns: NSError, resume: String) -> String {
        guard ns.domain == NSURLErrorDomain else { return "下载中断。\(resume)" }
        switch ns.code {
        case NSURLErrorNotConnectedToInternet: return "你的 Mac 没有联网。连上网络后\(resume)"
        case NSURLErrorTimedOut: return "连接下载服务器超时。\(resume)"
        case NSURLErrorNetworkConnectionLost: return "网络中断。\(resume)"
        case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
            return "连不上下载服务器（GitHub），你所在的网络可能无法直接访问。可稍后重试；也可\(alternateSourceHint)"
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateNotYetValid, NSURLErrorServerCertificateHasUnknownRoot:
            return "与下载服务器的安全连接失败（网络可能被代理或劫持）。换个网络后\(resume)"
        default: return "下载中断。\(resume)"
        }
    }

    static func mb(_ bytes: Int64) -> String {
        bytes >= 1 << 30 ? String(format: "%.2f GB", Double(bytes) / Double(1 << 30)) : String(format: "%.0f MB", Double(bytes) / Double(1 << 20))
    }
}

/// Resume point of an interrupted base download (`run/base-resume.plist`, 0600): URLSession's resume
/// data plus what it belongs to. Only reused for the same URL and the same expected SHA-256; the
/// finished archive is still hashed in full before anything is extracted.
struct BaseResume: Codable, Equatable {
    var url: String
    var expectedSHA256: String?
    var resumeData: Data
    /// Bytes already on disk when the download stopped (for 「继续下载（已下载 X）」).
    var receivedBytes: Int64?

    static let fileName = "base-resume.plist"
    static func file(runDir: URL) -> URL { runDir.appendingPathComponent(fileName) }

    static func load(runDir: URL) -> BaseResume? {
        guard let data = try? Data(contentsOf: file(runDir: runDir)) else { return nil }
        return try? PropertyListDecoder().decode(BaseResume.self, from: data)
    }

    func save(runDir: URL) throws {
        let e = PropertyListEncoder(); e.outputFormat = .binary
        try FileOps.writeAtomically(try e.encode(self), to: Self.file(runDir: runDir), mode: 0o600)
    }

    static func clear(runDir: URL) { try? FileManager.default.removeItem(at: file(runDir: runDir)) }

    /// The saved point applies to this download (same URL, same pinned / typed hash).
    func matches(url: String, expectedSHA256: String?) -> Bool {
        self.url == url.trimmingCharacters(in: .whitespacesAndNewlines) && self.expectedSHA256 == expectedSHA256
    }
}

/// Issue #24: the user paused the base download (`run/base-paused.plist`, 0600, atomic write). Per data root,
/// never in app preferences; only its presence matters. Not named `base-download-*` / `base-staging-*`, which
/// BaseInstaller.cleanLeftovers sweeps at launch.
struct BaseDownloadPause: Codable, Equatable {
    var pausedAt: Date

    static let fileName = "base-paused.plist"
    static func file(runDir: URL) -> URL { runDir.appendingPathComponent(fileName) }

    static func isMarked(runDir: URL) -> Bool { FileManager.default.fileExists(atPath: file(runDir: runDir).path) }

    static func mark(runDir: URL, at date: Date = Date()) throws {
        let e = PropertyListEncoder(); e.outputFormat = .binary
        try FileOps.writeAtomically(try e.encode(BaseDownloadPause(pausedAt: date)), to: file(runDir: runDir), mode: 0o600)
    }

    static func clear(runDir: URL) { try? FileManager.default.removeItem(at: file(runDir: runDir)) }
}

/// One https download into the data root's run/ (same volume as base/), with progress, cancel and resume.
final class BaseDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    enum Failure: Error, CustomStringConvertible {
        case http(Int), download(NSError), insecureRedirect(String)
        var description: String {
            switch self {
            case .http(let c): return "下载失败（HTTP \(c)）"
            case .insecureRedirect(let to): return "下载地址重定向到非 HTTPS 地址，已拒绝：\(to)"
            case .download(let e): return "下载失败：\(e.localizedDescription)（\(e.domain) \(e.code)）"
            }
        }
    }

    private let url: URL
    private let destination: URL
    private var session: URLSession?
    private var progress: ((Int64, Int64?, Double) -> Void)?
    private var progressSample = DownloadProgress()
    private var progressTimer: DispatchSourceTimer?
    private var received: Int64 = 0
    private var total: Int64?
    private var completion: ((Result<URL, Error>) -> Void)?
    /// Resume data URLSession produced when the transfer stopped (cancel or network error), plus the last
    /// byte offset observed from URLSession's public progress callbacks (`didWriteData` / `didResumeAtOffset`).
    private var onResumeData: ((Data, Int64?) -> Void)?
    private var moved: Result<URL, Error>?
    private var cancelled = false
    private var resumedFrom: Data?
    private var gotBytes = false
    private var refusedRedirect: URL?
    private var observedReceivedBytes: Int64 = 0
    private let lock = NSLock()

    private func recordObservedReceived(_ bytes: Int64) {
        lock.lock()
        observedReceivedBytes = bytes
        lock.unlock()
    }

    private func knownReceivedBytes() -> Int64? {
        lock.lock()
        let bytes = observedReceivedBytes
        lock.unlock()
        return bytes > 0 ? bytes : nil
    }

    /// Every redirect hop stays on https (the official asset hops from GitHub to its https object storage).
    static func allowsRedirect(to url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.host?.isEmpty == false else { return false }
        return true
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard Self.allowsRedirect(to: request.url) else {
            refusedRedirect = request.url ?? URL(string: "about:blank")
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(request)
    }

    init(url: URL, destination: URL) { self.url = url; self.destination = destination }

    func start(resumeData: Data? = nil, progress: @escaping (Int64, Int64?, Double) -> Void,
               onResumeData: @escaping (Data, Int64?) -> Void, completion: @escaping (Result<URL, Error>) -> Void) {
        self.progress = progress
        self.completion = completion
        self.onResumeData = onResumeData
        // Not ephemeral: resume data must refer to a partial file that outlives the session. No cache, no cookies.
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 6 * 3600
        let q = OperationQueue(); q.maxConcurrentOperationCount = 1
        let s = URLSession(configuration: config, delegate: self, delegateQueue: q)
        session = s
        progressTimer = DownloadProgress.ticker(on: q) { [weak self] in self?.expireRate() }
        resumedFrom = resumeData
        (resumeData.map { s.downloadTask(withResumeData: $0) } ?? s.downloadTask(with: url)).resume()
    }

    private func expireRate() {
        if let speed = progressSample.expireRate() { progress?(received, total, speed) }
    }

    /// Stops the transfer; URLSession hands back a resume point (via `onResumeData`) when the server allows one.
    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        guard let session else { return }
        session.getAllTasks { [weak self] tasks in
            let downloads = tasks.compactMap { $0 as? URLSessionDownloadTask }
            guard !downloads.isEmpty else { return session.invalidateAndCancel() }
            for t in downloads {
                t.cancel { [weak self] data in
                    guard let self, let data else { return }
                    self.onResumeData?(data, self.knownReceivedBytes())
                }
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        gotBytes = true
        let previousReceived = received
        let previousTotal = total
        received = totalBytesWritten
        recordObservedReceived(totalBytesWritten)
        total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        if let speed = progressSample.sample(received: received, complete: received == total) {
            progress?(received, total, speed)
        } else if received != previousReceived || total != previousTotal {
            progress?(received, total, progressSample.lastRate)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64,
                    expectedTotalBytes: Int64) {
        received = fileOffset
        recordObservedReceived(fileOffset)
        total = expectedTotalBytes > 0 ? expectedTotalBytes : nil
        progressSample = DownloadProgress(received: received)
        progress?(received, total, 0)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if refusedRedirect != nil { return }
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            moved = .failure(Failure.http(http.statusCode))
            return
        }
        // The temp file is deleted when this returns: move it now (into run/, next to base/).
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: location.path)
            received = (attributes[.size] as? NSNumber)?.int64Value ?? received
            let previousTotal = total
            total = received
            if let speed = progressSample.finishProgress(received: received, totalChanged: previousTotal != total) {
                progress?(received, total, speed)
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            moved = .success(destination)
        } catch {
            moved = .failure(BaseInstaller.Failure("保存下载文件失败：\(error.localizedDescription)"))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let wasCancelled = cancelled; lock.unlock()
        let ns = error as NSError?
        let resumeData = ns?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        if let resumeData, refusedRedirect == nil { onResumeData?(resumeData, knownReceivedBytes()) }
        // A stale resume point (partial file gone, server file changed): start over once, from zero.
        if !wasCancelled, refusedRedirect == nil, resumedFrom != nil, !gotBytes, resumeData == nil, ns?.domain == NSURLErrorDomain {
            resumedFrom = nil
            moved = nil
            received = 0
            recordObservedReceived(0)
            total = nil
            progressSample = DownloadProgress()
            progress?(received, total, 0)
            session.downloadTask(with: url).resume()
            return
        }
        let result: Result<URL, Error>
        if let refusedRedirect {
            result = .failure(Failure.insecureRedirect(refusedRedirect.absoluteString))
        } else if wasCancelled {
            result = .failure(BaseInstaller.Failure.cancelled)
        } else if let error {
            result = .failure(Failure.download(error as NSError))
        } else {
            result = moved ?? .failure(BaseInstaller.Failure("下载失败：没有收到文件"))
        }
        progressTimer?.cancel()
        progressTimer = nil
        session.finishTasksAndInvalidate()
        let done = completion
        completion = nil
        progress = nil
        onResumeData = nil
        done?(result)
    }
}

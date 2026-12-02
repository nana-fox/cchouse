import AppKit
import CCHCore
import Foundation

/// 「获取系统底包」: download (https, live progress, cancel) or import, then BaseInstaller's verified swap.
@MainActor
final class BaseSetup: ObservableObject {
    enum State: Equatable {
        case idle
        case working(title: String, detail: String?, fraction: Double?)
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published var url: String = BaseSetup.defaultURL
    @Published var sha256: String = BaseSetup.officialSHA256 ?? ""

    /// Release asset URL baked into Info.plist (`CCHBaseURL`); empty until a release exists.
    nonisolated static var defaultURL: String {
        ((Bundle.main.object(forInfoDictionaryKey: "CCHBaseURL") as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// SHA-256 of the official archive (`CCHBaseSHA256`); only meaningful together with `CCHBaseURL`.
    nonisolated static var officialSHA256: String? {
        guard !defaultURL.isEmpty else { return nil }
        return (Bundle.main.object(forInfoDictionaryKey: "CCHBaseSHA256") as? String).flatMap(BaseManifest.normalizeSHA256)
    }

    /// The archive SHA-256 a download must match. The official URL always uses the pinned official hash,
    /// whatever the field says; any other URL uses the field (optional).
    nonisolated static func expectedSHA256(url: String, typed: String, officialURL: String = defaultURL,
                               officialSHA: String? = officialSHA256) -> String? {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let officialSHA, !officialURL.isEmpty, u == officialURL { return officialSHA }
        return BaseManifest.normalizeSHA256(typed)
    }

    /// The current URL is the official one with a pinned hash (the SHA field is then ignored).
    var usesOfficialSHA256: Bool {
        Self.officialSHA256 != nil && url.trimmingCharacters(in: .whitespacesAndNewlines) == Self.defaultURL
    }

    /// No official URL configured and nothing typed: the user has to choose a source.
    var needsSource: Bool { url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private let store: AccountStore
    private let onInstalled: (BaseManifest.Release) -> Void
    private var installer: BaseInstaller?
    private var download: BaseDownload?

    init(store: AccountStore, onInstalled: @escaping (BaseManifest.Release) -> Void) {
        self.store = store
        self.onInstalled = onInstalled
    }

    var isWorking: Bool { if case .working = state { return true }; return false }

    /// nil when the URL / SHA-256 fields can start a download, else what is wrong with them.
    var downloadProblem: String? {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if u.isEmpty { return "尚未配置官方下载地址：请导入本地底包，或填写底包下载链接" }
        guard let parsed = URL(string: u), parsed.scheme?.lowercased() == "https", parsed.host?.isEmpty == false else {
            return "仅支持 https:// 下载链接"
        }
        if !sha256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, BaseManifest.normalizeSHA256(sha256) == nil {
            return "SHA-256 应为 64 位十六进制"
        }
        return nil
    }

    func startDownload() {
        guard !isWorking, downloadProblem == nil, let remote = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        let expected = Self.expectedSHA256(url: url, typed: sha256)
        let dest = store.paths.runDir.appendingPathComponent(BaseInstaller.downloadPrefix + UUID().uuidString + ".part")
        state = .working(title: "正在连接…", detail: nil, fraction: nil)
        let dl = BaseDownload(url: remote, destination: dest)
        download = dl
        dl.start(progress: { [weak self] received, total in
            DispatchQueue.main.async {
                guard let self, self.download === dl else { return }
                let detail = total.map { "\(Self.mb(received)) / \(Self.mb($0))" } ?? Self.mb(received)
                self.state = .working(title: "正在下载系统底包", detail: detail, fraction: total.map { Double(received) / Double(max($0, 1)) })
            }
        }, completion: { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.download === dl else { try? FileManager.default.removeItem(at: dest); return }
                self.download = nil
                switch result {
                case .success(let file):
                    self.install(cleanup: file) { inst, progress in try inst.installArchive(file, expectedSHA256: expected, progress: progress) }
                case .failure(let e):
                    try? FileManager.default.removeItem(at: dest)
                    self.state = (e as? BaseInstaller.Failure) == .cancelled ? .idle : .failed("\(e)")
                }
            }
        })
    }

    /// NSOpenPanel: a `.tar.zst` (or other tar) archive, or an existing base directory.
    func chooseImport() {
        guard !isWorking else { return }
        let panel = NSOpenPanel()
        panel.title = "导入系统底包"
        panel.message = "选择底包压缩包（.tar.zst），或含 debian13-arm64.raw / .efi / manifest.json 的底包文件夹"
        panel.prompt = "导入"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        importItem(picked)
    }

    func importItem(_ picked: URL) {
        guard !isWorking else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: picked.path, isDirectory: &isDir) else { state = .failed("找不到 \(picked.path)"); return }
        state = .working(title: "正在准备…", detail: picked.lastPathComponent, fraction: nil)
        if isDir.boolValue {
            install(cleanup: nil) { inst, progress in try inst.installDirectory(picked, progress: progress) }
        } else {
            // A local archive may be self-built: the download SHA field does not apply; the manifest's
            // disk / EFI hashes and capabilities are still enforced by BaseInstaller.verify.
            install(cleanup: nil) { inst, progress in try inst.installArchive(picked, expectedSHA256: nil, progress: progress) }
        }
    }

    func cancel() {
        download?.cancel()
        download = nil
        if let installer {
            installer.cancel() // the install task reports back and returns to idle; nothing is kept
            state = .working(title: "正在取消…", detail: nil, fraction: nil)
        } else {
            state = .idle
        }
    }

    func dismissError() { if case .failed = state { state = .idle } }

    private func install(cleanup: URL?, _ work: @escaping @Sendable (BaseInstaller, @escaping (BaseInstaller.Step) -> Void) throws -> BaseManifest.Release) {
        let inst = BaseInstaller(store: store)
        installer = inst
        let progress: (BaseInstaller.Step) -> Void = { [weak self] step in
            DispatchQueue.main.async {
                guard let self, self.installer === inst, !inst.isCancelled else { return }
                self.state = Self.describe(step)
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
                    self.state = .idle
                    self.onInstalled(release)
                case .failure(let e):
                    self.state = (e as? BaseInstaller.Failure) == .cancelled ? .idle : .failed("\(e)")
                }
            }
        }
    }

    static func describe(_ step: BaseInstaller.Step) -> State {
        switch step {
        case .hashing(let f): return .working(title: "正在校验底包 SHA-256", detail: "\(Int(f * 100))%", fraction: f)
        case .extracting(let f): return .working(title: "正在解压系统底包", detail: "\(Int(f * 100))%", fraction: f)
        case .copying: return .working(title: "正在复制系统底包", detail: nil, fraction: nil)
        case .verifying(let f): return .working(title: "正在校验完整性（SHA-256）", detail: "\(Int(f * 100))%", fraction: f)
        case .installing: return .working(title: "正在安装…", detail: nil, fraction: 1)
        }
    }

    static func mb(_ bytes: Int64) -> String {
        bytes >= 1 << 30 ? String(format: "%.2f GB", Double(bytes) / Double(1 << 30)) : String(format: "%.0f MB", Double(bytes) / Double(1 << 20))
    }
}

/// One https download into the data root's run/ (same volume as base/), with progress and cancel.
final class BaseDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let url: URL
    private let destination: URL
    private var session: URLSession?
    private var progress: ((Int64, Int64?) -> Void)?
    private var completion: ((Result<URL, Error>) -> Void)?
    private var moved: Result<URL, Error>?
    private var cancelled = false
    private let lock = NSLock()

    init(url: URL, destination: URL) { self.url = url; self.destination = destination }

    func start(progress: @escaping (Int64, Int64?) -> Void, completion: @escaping (Result<URL, Error>) -> Void) {
        self.progress = progress
        self.completion = completion
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 6 * 3600
        let q = OperationQueue(); q.maxConcurrentOperationCount = 1
        let s = URLSession(configuration: config, delegate: self, delegateQueue: q)
        session = s
        s.downloadTask(with: url).resume()
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        session?.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress?(totalBytesWritten, totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            moved = .failure(BaseInstaller.Failure("下载失败（HTTP \(http.statusCode)）"))
            return
        }
        // The temp file is deleted when this returns: move it now (into run/, next to base/).
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            moved = .success(destination)
        } catch {
            moved = .failure(BaseInstaller.Failure("保存下载文件失败：\(error.localizedDescription)"))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let wasCancelled = cancelled; lock.unlock()
        let result: Result<URL, Error>
        if wasCancelled {
            result = .failure(BaseInstaller.Failure.cancelled)
        } else if let error {
            result = .failure(BaseInstaller.Failure("下载失败：\(error.localizedDescription)"))
        } else {
            result = moved ?? .failure(BaseInstaller.Failure("下载失败：没有收到文件"))
        }
        session.finishTasksAndInvalidate()
        let done = completion
        completion = nil
        progress = nil
        done?(result)
    }
}

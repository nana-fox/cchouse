import CCHCore
import Combine
import Foundation

/// Owns the download generation, the offline installer and the public disk cutover.
@MainActor
final class BaseSetup: ObservableObject {
    enum State: Equatable {
        case idle
        case working(title: String, detail: String?, fraction: Double?)
        case failed(String, detail: String?)
    }

    private enum Prepared: Sendable {
        case system
        case claude(PreparedClaudeComponent)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var downloadPaused: Bool
    @Published private(set) var hasPartial = false
    private(set) var cancelling = false
    private var installFraction: Double?
    private var claudeDownloading = false
    private var work: Task<Void, Never>?
    private var generation = UUID()
    private var systemProgress: ComponentDownloadProgress?
    private var claudeProgress: ComponentDownloadProgress?

    struct Inputs: Sendable {
        let manifest: RuntimeManifest
        let indexSize: UInt64
        let downloader: any ComponentDownloaderProtocol
        let provisioner: any LocalProvisionerProtocol
        let guestBin: any GuestBinProviding

        init(manifest: RuntimeManifest, indexSize: UInt64, downloader: any ComponentDownloaderProtocol,
             provisioner: any LocalProvisionerProtocol, guestBin: any GuestBinProviding) {
            self.manifest = manifest
            self.indexSize = indexSize
            self.downloader = downloader
            self.provisioner = provisioner
            self.guestBin = guestBin
        }

        static func bundled(in paths: CCHPaths, bundle: Bundle) throws -> Self {
            guard let resources = bundle.resourceURL,
                  let url = bundle.url(forResource: "runtime-manifest", withExtension: "json"),
                  let guestBin = try GuestBinStore.bundled(in: paths, bundle: bundle) else {
                throw ProvisioningError.invalidComponents
            }
            let manifest = try BaseSetup.readManifest(url)
            let index = resources.appendingPathComponent(manifest.packagesIndex.resource)
            guard let size = try index.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
                throw ProvisioningError.invalidComponents
            }
            return Self(manifest: manifest, indexSize: UInt64(size),
                        downloader: ComponentDownloader(paths: paths, resources: resources),
                        provisioner: try LocalProvisioner(paths: paths, manifest: manifest, bundle: bundle),
                        guestBin: guestBin)
        }

        func total(system: Bool, claude: Bool) throws -> UInt64 {
            let systemSizes = system ? [manifest.debianImage.sizeBytes, indexSize] + manifest.debPackages.map(\.sizeBytes) : []
            let claudeSizes = claude ? [max(manifest.claudeCode.zstSizeBytes, manifest.claudeCode.rawSizeBytes)] : []
            return try (systemSizes + claudeSizes).reduce(0) { total, size in
                let (next, overflow) = total.addingReportingOverflow(size)
                guard !overflow else { throw ComponentDownloader.Failure.invalidSize }
                return next
            }
        }
    }

    private let store: AccountStore
    private let claudeCache: ClaudeCache
    private let inputs: Inputs?
    private let onFinished: (Bool) -> Void
    var manifest: RuntimeManifest? { inputs?.manifest }

    convenience init(store: AccountStore, claudeCache: ClaudeCache, bundle: Bundle = .main,
                     onFinished: @escaping (Bool) -> Void) {
        self.init(store: store, claudeCache: claudeCache, inputs: try? .bundled(in: store.paths, bundle: bundle),
                  onFinished: onFinished)
    }

    init(store: AccountStore, claudeCache: ClaudeCache, inputs: Inputs?, onFinished: @escaping (Bool) -> Void) {
        self.store = store
        self.claudeCache = claudeCache
        self.inputs = inputs
        self.onFinished = onFinished
        downloadPaused = FileManager.default.fileExists(atPath: store.paths.runDir.appendingPathComponent("base-paused").path)
        refreshPartials()
    }

    private nonisolated static func readManifest(_ url: URL) throws -> RuntimeManifest {
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: url))
        try manifest.validate()
        return manifest
    }

    var isWorking: Bool { work != nil }
    var needsAttention: Bool {
        if case .failed = state { return true }
        return downloadPaused
    }
    private var pauseFile: URL { store.paths.runDir.appendingPathComponent("base-paused") }

    private func requirements(_ manifest: RuntimeManifest) -> (system: Bool, claude: Bool) {
        let installed = claudeCache.installedVersion.flatMap(ReleaseVersion.init)
        let pinned = ReleaseVersion(manifest.claudeCode.version)
        return (store.baseInfo?.diskID != manifest.diskID,
                installed.map { current in pinned.map { current < $0 } ?? true } ?? true)
    }

    func estimatedDownloadBytes() async -> UInt64? {
        guard let manifest else { return nil }
        let needed = requirements(manifest)
        let paths = store.paths
        return await Task.detached(priority: .utility) {
            ComponentDownloader.estimatedDownloadBytes(manifest, in: paths, system: needed.system, claude: needed.claude)
        }.value
    }

    func start() {
        guard work == nil, !claudeCache.isWorking else { return }
        guard let inputs else {
            state = .failed("应用内置的运行环境文件缺失或无效。请重新安装 cchouse。已下载的部分已保留。", detail: nil)
            return
        }
        let manifest = inputs.manifest
        let (systemNeeded, claudeNeeded) = requirements(manifest)
        let total: UInt64
        do {
            total = try inputs.total(system: systemNeeded, claude: claudeNeeded)
            try store.ensureLayout()
            try setPaused(false)
        } catch { state = Self.failure(error); return }

        let id = UUID()
        generation = id
        systemProgress = nil
        claudeProgress = nil
        installFraction = nil
        claudeDownloading = claudeNeeded
        work = Task {
            var succeeded = false
            do {
                let claude = try await Self.prepare(inputs, store: store, systemNeeded: systemNeeded, claudeNeeded: claudeNeeded,
                    systemProgress: downloadCallback(id, total: total, claude: false),
                    claudeProgress: downloadCallback(id, total: total, claude: true),
                    installProgress: { [self] progress in
                        DispatchQueue.main.async {
                            guard self.accepts(id) else { return }
                            self.installFraction = progress.fractionCompleted * 0.9
                            self.showProgress(total: total)
                        }
                    })
                try Task.checkCancellation()
                if let claude {
                    installFraction = 0.95
                    showProgress(total: total)
                    try await claudeCache.installPinned(claude, manifest: manifest.claudeCode)
                }
                succeeded = true
                state = .idle
            } catch {
                if Task.isCancelled {
                    state = .idle
                } else {
                    let failure = Self.failure(error)
                    state = failure
                    if case .failed(let message, let detail) = failure {
                        NSLog("cchouse: runtime preparation failed: \(message) \(detail ?? "")")
                    }
                }
            }
            work = nil
            cancelling = false
            refreshPartials()
            onFinished(succeeded)
        }
        showProgress(total: total)
    }

    private nonisolated static func prepare(
        _ inputs: Inputs, store: AccountStore, systemNeeded: Bool, claudeNeeded: Bool,
        systemProgress: @escaping @Sendable (ComponentDownloadProgress) -> Void,
        claudeProgress: @escaping @Sendable (ComponentDownloadProgress) -> Void,
        installProgress: @escaping @Sendable (ProvisioningProgress) -> Void
    ) async throws -> PreparedClaudeComponent? {
        let manifest = inputs.manifest
        let staging = store.paths.baseStagingDir(UUID())
        defer { try? FileManager.default.removeItem(at: staging) }
        return try await withThrowingTaskGroup(of: Prepared.self) { group in
            if systemNeeded {
                group.addTask {
                    let components = try await inputs.downloader.prepareSystemComponents(manifest, progress: systemProgress)
                    let bin = try await inputs.guestBin.prepareGuestBin()
                    let result = try await inputs.provisioner.provision(components, stagingDir: staging, guestBinDir: bin,
                                                                progress: installProgress)
                    guard result.succeeded else { throw ProvisioningError.invalidImage }
                    return .system
                }
            }
            if claudeNeeded {
                group.addTask { .claude(try await inputs.downloader.prepareClaudeCode(manifest, progress: claudeProgress)) }
            }

            var claude: PreparedClaudeComponent?
            for try await prepared in group {
                if case .claude(let artifact) = prepared { claude = artifact }
            }
            if systemNeeded {
                try store.commitBaseStaging(staging, expectedDiskID: manifest.diskID, isCancelled: { Task.isCancelled })
                // A cache cleanup error cannot undo a disk already committed.
                try? await inputs.downloader.garbageCollect(retaining: manifest)
            }
            return claude
        }
    }

    private func accepts(_ id: UUID) -> Bool { work != nil && generation == id && !cancelling }

    private func downloadCallback(_ id: UUID, total: UInt64, claude: Bool) -> @Sendable (ComponentDownloadProgress) -> Void {
        { [weak self] progress in
            DispatchQueue.main.async {
                guard let self, self.accepts(id) else { return }
                if claude {
                    self.claudeProgress = progress
                    self.claudeDownloading = progress.completedBytes < progress.totalBytes
                } else {
                    self.systemProgress = progress
                }
                self.showProgress(total: total)
            }
        }
    }

    private func showProgress(total: UInt64) {
        let samples = [systemProgress, claudeProgress].compactMap { $0 }
        let bytes = samples.reduce(UInt64(0)) { $0 + $1.completedBytes }
        let rate = samples.reduce(0.0) { $0 + $1.bytesPerSecond }
        let switching = samples.contains(where: \.isSwitchingSource)
        let detail = DownloadProgress.detail(received: Int64(clamping: bytes), total: Int64(clamping: total), bytesPerSecond: rate)
        if let installFraction {
            state = .working(title: "正在安装运行环境…", detail: claudeDownloading
                             ? (switching ? "正在切换下载源… · \(detail)" : detail) : nil, fraction: installFraction)
        } else {
            let title = switching ? "正在切换下载源…" : "正在下载运行环境…"
            state = .working(title: title, detail: detail, fraction: total == 0 ? nil : Double(bytes) / Double(total))
        }
    }

    func cancel() {
        guard let work, !cancelling else { return }
        if installFraction == nil || claudeDownloading {
            do { try setPaused(true) }
            catch { NSLog("cchouse: runtime download pause could not be saved") }
        }
        cancelling = true
        state = .working(title: "正在取消…", detail: nil, fraction: nil)
        work.cancel()
    }

    func stop() {
        cancelling = true
        work?.cancel()
    }

    func waitUntilStopped() async { await work?.value }

    func discardResume() {
        guard work == nil else { return }
        do {
            try store.ensureLayout()
            try ComponentDownloader.discardPartials(in: store.paths)
            refreshPartials()
        } catch { state = .failed("无法清除未完成的下载，已下载完成的组件仍保留。", detail: nil) }
    }

    private func refreshPartials() {
        hasPartial = ComponentDownloader.hasPartials(in: store.paths)
    }

    private func setPaused(_ value: Bool) throws {
        guard downloadPaused != value else { return }
        try store.ensureLayout()
        if value {
            try FileOps.writeAtomically(Data("paused\n".utf8), to: pauseFile, mode: 0o600)
        } else {
            try FileManager.default.removeItem(at: pauseFile)
        }
        downloadPaused = value
    }

    nonisolated static func cleanStaging(in paths: CCHPaths) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: paths.runDir, includingPropertiesForKeys: nil) else { return }
        for file in files where paths.isBaseStagingDirectory(file) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func failure(_ error: Error) -> State {
        let message: String
        var detail: String?
        switch error {
        case ComponentDownloader.Failure.sourcesExhausted(let sources):
            message = "下载未完成，请稍后重试。"
            detail = sources.map { "\($0.host)（\($0.statusOrReason)）" }.joined(separator: "\n")
        case let error as ComponentDownloader.Failure:
            message = error.localizedDescription
        case let error as ProvisioningError:
            message = "安装运行环境未完成，请重试。"
            detail = error.localizedDescription
        default:
            message = "准备运行环境未完成，请重试。"
            let error = error as NSError
            detail = Redactor.forCurrentUser.redact("\(error.domain) (\(error.code))")
        }
        return .failed("\(message)已下载的部分已保留。", detail: detail)
    }
}

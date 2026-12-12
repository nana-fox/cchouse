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

    enum BackgroundPhase: Equatable {
        case idle
        case downloading
        case waitingForIdle
        case provisioning
        case retryScheduled(attempt: Int)
        case pausedInsufficientDiskSpace(required: UInt64, available: UInt64)
        case failed(String)
    }

    nonisolated static let defaultBackgroundRetryDelays: [Duration] = [
        .seconds(15), .seconds(30), .seconds(60), .seconds(120), .seconds(300)
    ]

    private enum Prepared: Sendable {
        case system
        case claude(PreparedClaudeComponent)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var backgroundPhase: BackgroundPhase = .idle
    @Published private(set) var downloadPaused: Bool
    @Published private(set) var hasPartial = false
    private(set) var cancelling = false
    private var installFraction: Double?
    private var claudeDownloading = false
    private var work: Task<Void, Never>?
    private var backgroundTask: Task<Void, Never>?
    private var backgroundTaskID: UUID?
    private var backgroundGeneration = UUID()
    private var preparedSystemComponents: PreparedSystemComponents?
    private var backgroundRetryAttempt = 0
    private var generation = UUID()
    private var systemProgress: ComponentDownloadProgress?
    private var claudeProgress: ComponentDownloadProgress?

    struct Inputs: Sendable {
        let manifest: RuntimeManifest
        let indexSize: UInt64
        let downloader: any ComponentDownloaderProtocol
        let provisioner: any LocalProvisionerProtocol
        let guestBin: any GuestBinProviding
        let freeBytes: @Sendable (URL) throws -> UInt64

        init(manifest: RuntimeManifest, indexSize: UInt64, downloader: any ComponentDownloaderProtocol,
             provisioner: any LocalProvisionerProtocol, guestBin: any GuestBinProviding,
             freeBytes: @escaping @Sendable (URL) throws -> UInt64 = { try ComponentDownloader.availableBytes(at: $0) }) {
            self.manifest = manifest
            self.indexSize = indexSize
            self.downloader = downloader
            self.provisioner = provisioner
            self.guestBin = guestBin
            self.freeBytes = freeBytes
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
    private let canProvisionNow: @MainActor () -> Bool
    private let retryDelays: [Duration]
    private let onFinished: (Bool) -> Void
    private let onBackgroundFinished: ((Bool) -> Void)?
    var manifest: RuntimeManifest? { inputs?.manifest }

    convenience init(store: AccountStore, claudeCache: ClaudeCache, bundle: Bundle = .main,
                     canProvisionNow: @escaping @MainActor () -> Bool = { true },
                     retryDelays: [Duration] = BaseSetup.defaultBackgroundRetryDelays,
                     onBackgroundFinished: ((Bool) -> Void)? = nil,
                     onFinished: @escaping (Bool) -> Void) {
        self.init(store: store, claudeCache: claudeCache, inputs: try? .bundled(in: store.paths, bundle: bundle),
                  canProvisionNow: canProvisionNow, retryDelays: retryDelays,
                  onBackgroundFinished: onBackgroundFinished, onFinished: onFinished)
    }

    init(store: AccountStore, claudeCache: ClaudeCache, inputs: Inputs?,
         canProvisionNow: @escaping @MainActor () -> Bool = { true },
         retryDelays: [Duration] = BaseSetup.defaultBackgroundRetryDelays,
         onBackgroundFinished: ((Bool) -> Void)? = nil,
         onFinished: @escaping (Bool) -> Void) {
        self.store = store
        self.claudeCache = claudeCache
        self.inputs = inputs
        self.canProvisionNow = canProvisionNow
        self.retryDelays = retryDelays
        self.onBackgroundFinished = onBackgroundFinished
        self.onFinished = onFinished
        downloadPaused = FileManager.default.fileExists(atPath: store.paths.runDir.appendingPathComponent("base-paused").path)
        refreshPartials()
    }

    private nonisolated static func readManifest(_ url: URL) throws -> RuntimeManifest {
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: url))
        try manifest.validate()
        return manifest
    }

    /// Foreground setup work (first-time onboarding or explicit manual start).
    var isWorking: Bool { work != nil }
    /// Silent background download, idle wait, backoff retry, or idle provisioning.
    var isBackgroundWorking: Bool {
        switch backgroundPhase {
        case .downloading, .waitingForIdle, .provisioning, .retryScheduled: return true
        case .idle, .pausedInsufficientDiskSpace, .failed: return false
        }
    }
    /// Any live task (foreground or background) that quit must cancel and drain.
    var hasActiveWork: Bool { work != nil || backgroundTask != nil }
    var needsAttention: Bool {
        if case .failed = state { return true }
        return downloadPaused
    }
    private var pauseFile: URL { store.paths.runDir.appendingPathComponent("base-paused") }

    func start() {
        guard work == nil, !claudeCache.isWorking else { return }
        guard let inputs else {
            state = .failed("应用内置的运行环境文件缺失或无效。请重新安装 cchouse。已下载的部分已保留。", detail: nil)
            return
        }
        let manifest = inputs.manifest
        let systemNeeded = store.baseInfo?.diskID != manifest.diskID
        let installed = claudeCache.installedVersion.flatMap(ReleaseVersion.init)
        let pinned = ReleaseVersion(manifest.claudeCode.version)
        let claudeNeeded = installed.map { current in pinned.map { current < $0 } ?? true } ?? true
        let total: UInt64
        do {
            total = try inputs.total(system: systemNeeded, claude: claudeNeeded)
            try store.ensureLayout()
            try setPaused(false)
        } catch { state = Self.failure(error); return }

        // Stop any silent background work before starting foreground preparation.
        let previousBackground = cancelBackgroundTask()

        let id = UUID()
        generation = id
        systemProgress = nil
        claudeProgress = nil
        installFraction = nil
        claudeDownloading = claudeNeeded
        work = Task {
            await previousBackground?.value
            var succeeded = false
            do {
                try Task.checkCancellation()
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

    /// Starts silent background download + idle provisioning when an older usable base exists
    /// and the bundled manifest targets a newer diskID.
    func startBackgroundIfNeeded() {
        guard work == nil, backgroundTask == nil, let inputs else { return }
        guard let installedDiskID = store.baseInfo?.diskID, installedDiskID != inputs.manifest.diskID else {
            preparedSystemComponents = nil
            backgroundPhase = .idle
            return
        }
        if backgroundPhase == .waitingForIdle, let components = preparedSystemComponents {
            if canProvisionNow() {
                startBackgroundProvisioning(inputs: inputs, components: components)
            }
            return
        }
        backgroundRetryAttempt = 0
        startBackgroundDownload(inputs: inputs)
    }

    /// Re-checks idle resource availability when an account stops or an operation finishes.
    func notifyResourceAvailabilityChanged() {
        guard work == nil, backgroundTask == nil, backgroundPhase == .waitingForIdle,
              let inputs, let components = preparedSystemComponents else { return }
        guard store.baseInfo?.diskID != inputs.manifest.diskID else {
            preparedSystemComponents = nil
            backgroundPhase = .idle
            return
        }
        guard canProvisionNow() else { return }
        startBackgroundProvisioning(inputs: inputs, components: components)
    }

    /// Wakes a backoff-scheduled or network-failed background download when host connectivity returns.
    func notifyNetworkRestored() {
        guard work == nil, let inputs else { return }
        guard let installedDiskID = store.baseInfo?.diskID, installedDiskID != inputs.manifest.diskID else { return }
        switch backgroundPhase {
        case .retryScheduled:
            let previous = cancelBackgroundTask()
            startBackgroundDownload(inputs: inputs, after: previous)
        case .failed:
            backgroundRetryAttempt = 0
            startBackgroundDownload(inputs: inputs)
        case .idle, .downloading, .waitingForIdle, .provisioning, .pausedInsufficientDiskSpace:
            break
        }
    }

    func cancelBackground() {
        _ = cancelBackgroundTask()
    }

    @discardableResult
    private func cancelBackgroundTask() -> Task<Void, Never>? {
        backgroundGeneration = UUID()
        preparedSystemComponents = nil
        backgroundRetryAttempt = 0
        let task = backgroundTask
        task?.cancel()
        backgroundPhase = .idle
        return task
    }

    private func startBackgroundDownload(inputs: Inputs, after previous: Task<Void, Never>? = nil) {
        let id = UUID()
        let taskID = UUID()
        backgroundGeneration = id
        backgroundTaskID = taskID
        backgroundPhase = .downloading
        backgroundTask = Task {
            defer { if self.backgroundTaskID == taskID { self.backgroundTask = nil } }
            await previous?.value
            guard !Task.isCancelled, self.backgroundGeneration == id else { return }
            let manifest = inputs.manifest
            while !Task.isCancelled, self.backgroundGeneration == id {
                guard self.store.baseInfo?.diskID != manifest.diskID else {
                    self.preparedSystemComponents = nil
                    self.backgroundPhase = .idle
                    return
                }
                self.backgroundPhase = .downloading
                do {
                    try self.store.ensureLayout()
                    let components = try await inputs.downloader.prepareSystemComponents(manifest) { _ in }
                    try Task.checkCancellation()
                    guard self.backgroundGeneration == id else { return }
                    self.backgroundRetryAttempt = 0
                    self.preparedSystemComponents = components
                    self.refreshPartials()
                    if self.canProvisionNow() {
                        self.startBackgroundProvisioning(inputs: inputs, components: components)
                    } else {
                        self.backgroundPhase = .waitingForIdle
                    }
                    return
                } catch is CancellationError {
                    if self.backgroundGeneration == id {
                        self.backgroundPhase = .idle
                        self.refreshPartials()
                    }
                    return
                } catch ComponentDownloader.Failure.insufficientDiskSpace(let required, let available) {
                    guard self.backgroundGeneration == id else { return }
                    self.backgroundPhase = .pausedInsufficientDiskSpace(required: required, available: available)
                    self.refreshPartials()
                    NSLog("cchouse: background runtime download paused: insufficient disk space (need \(required), available \(available))")
                    return
                } catch {
                    if Task.isCancelled {
                        if self.backgroundGeneration == id {
                            self.backgroundPhase = .idle
                            self.refreshPartials()
                        }
                        return
                    }
                    guard self.backgroundGeneration == id else { return }
                    self.refreshPartials()
                    if Self.isRetryableBackgroundDownloadError(error), self.backgroundRetryAttempt < self.retryDelays.count {
                        let delay = self.retryDelays[self.backgroundRetryAttempt]
                        self.backgroundRetryAttempt += 1
                        self.backgroundPhase = .retryScheduled(attempt: self.backgroundRetryAttempt)
                        NSLog("cchouse: background runtime download retry \(self.backgroundRetryAttempt) scheduled after error: \(error.localizedDescription)")
                        do {
                            try await Task.sleep(for: delay)
                        } catch {
                            if self.backgroundGeneration == id {
                                self.backgroundPhase = .idle
                            }
                            return
                        }
                        continue
                    }
                    let message = Self.backgroundErrorSummary(error)
                    self.backgroundPhase = .failed(message)
                    NSLog("cchouse: background runtime download failed: \(message)")
                    self.onBackgroundFinished?(false)
                    return
                }
            }
            if self.backgroundGeneration == id {
                self.backgroundPhase = .idle
            }
        }
    }

    private func startBackgroundProvisioning(inputs: Inputs, components: PreparedSystemComponents) {
        let id = UUID()
        let taskID = UUID()
        backgroundGeneration = id
        backgroundTaskID = taskID
        backgroundPhase = .provisioning
        backgroundTask = Task {
            defer { if self.backgroundTaskID == taskID { self.backgroundTask = nil } }
            let manifest = inputs.manifest
            var succeeded = false
            do {
                try Task.checkCancellation()
                guard self.store.baseInfo?.diskID != manifest.diskID else {
                    self.preparedSystemComponents = nil
                    self.backgroundPhase = .idle
                    return
                }
                let available = try inputs.freeBytes(self.store.paths.root)
                guard available >= manifest.requiredFreeBytes else {
                    throw ComponentDownloader.Failure.insufficientDiskSpace(required: manifest.requiredFreeBytes, available: available)
                }
                try await Self.provisionAndCommit(inputs, store: self.store, components: components)
                try Task.checkCancellation()
                succeeded = true
                if self.backgroundGeneration == id {
                    self.preparedSystemComponents = nil
                    self.backgroundPhase = .idle
                }
            } catch is CancellationError {
                if self.backgroundGeneration == id {
                    self.preparedSystemComponents = nil
                    self.backgroundPhase = .idle
                }
            } catch ComponentDownloader.Failure.insufficientDiskSpace(let required, let available) {
                if self.backgroundGeneration == id {
                    self.backgroundPhase = .pausedInsufficientDiskSpace(required: required, available: available)
                    NSLog("cchouse: background runtime provisioning paused: insufficient disk space (need \(required), available \(available))")
                }
            } catch {
                if Task.isCancelled {
                    if self.backgroundGeneration == id {
                        self.preparedSystemComponents = nil
                        self.backgroundPhase = .idle
                    }
                } else if self.backgroundGeneration == id {
                    self.preparedSystemComponents = nil
                    let message = Self.backgroundErrorSummary(error)
                    self.backgroundPhase = .failed(message)
                    NSLog("cchouse: background runtime provisioning failed: \(message)")
                }
            }
            if self.backgroundGeneration == id {
                self.refreshPartials()
                if succeeded || { if case .failed = self.backgroundPhase { return true }; return false }() {
                    self.onBackgroundFinished?(succeeded)
                }
            }
        }
    }

    private nonisolated static func provisionAndCommit(
        _ inputs: Inputs, store: AccountStore, components: PreparedSystemComponents
    ) async throws {
        let manifest = inputs.manifest
        let staging = store.paths.baseStagingDir(UUID())
        defer { try? FileManager.default.removeItem(at: staging) }
        let bin = try await inputs.guestBin.prepareGuestBin()
        let result = try await inputs.provisioner.provision(components, stagingDir: staging, guestBinDir: bin) { _ in }
        guard result.succeeded else { throw ProvisioningError.invalidImage }
        try Task.checkCancellation()
        guard store.baseInfo?.diskID != manifest.diskID else { return }
        try store.commitBaseStaging(staging, expectedDiskID: manifest.diskID, isCancelled: { Task.isCancelled })
        // A cache cleanup error cannot undo a disk already committed.
        try? await inputs.downloader.garbageCollect(retaining: manifest)
    }

    private static func isRetryableBackgroundDownloadError(_ error: Error) -> Bool {
        switch error {
        case ComponentDownloader.Failure.sourcesExhausted:
            return true
        case is URLError:
            return true
        default:
            return false
        }
    }

    private static func backgroundErrorSummary(_ error: Error) -> String {
        switch failure(error) {
        case .failed(let message, let detail):
            return detail.map { "\(message) \($0)" } ?? message
        case .idle, .working:
            return error.localizedDescription
        }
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
        _ = cancelBackgroundTask()
    }

    func waitUntilStopped() async {
        while let task = work ?? backgroundTask {
            await task.value
        }
    }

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

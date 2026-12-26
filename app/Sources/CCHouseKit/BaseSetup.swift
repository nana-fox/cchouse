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
    nonisolated static let defaultForegroundUpgradeRetryDelays: [Duration] = [
        .seconds(2), .seconds(5)
    ]
    nonisolated static let defaultIdleGraceDelay: Duration = .seconds(2)

    private enum Prepared: Sendable {
        case system
        case claude(PreparedClaudeComponent)
    }

    /// Thrown by `beforeVMStart` when resources became busy during extraction/seed creation,
    /// so background provisioning preserves verified components and re-enters `waitingForIdle`.
    struct ResourceBusyYield: Error {}

    private enum ForegroundArbitrationStage {
        case idle
        case drainingBackground
        case downloading
        case provisioning
        case verifying
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var backgroundPhase: BackgroundPhase = .idle
    @Published private(set) var downloadPaused: Bool
    @Published private(set) var hasPartial = false
    private(set) var cancelling = false
    private var pausing = false
    private var downloadFailed = false
    /// The foreground work is only downloading, so stopping it is a pause. After a failure: the download is what failed.
    var downloading: Bool {
        if case .failed = state { return downloadFailed }
        return cancelling ? pausing : foregroundStage == .downloading && installFraction == nil
    }
    private var stopped = false
    private var installFraction: Double?
    private var claudeDownloading = false
    private var work: Task<Void, Never>?
    @Published private var foregroundStage: ForegroundArbitrationStage = .idle
    private var backgroundTask: Task<Void, Never>?
    private var backgroundTaskID: UUID?
    private var idleGraceTask: Task<Void, Never>?
    private var backgroundGeneration = UUID()
    private var backgroundProvisioningVMReleased = false
    private var awaitingMediaRelease = false
    private var backgroundFailureRetryableOnNetwork = false
    private var preparedSystemComponents: PreparedSystemComponents?
    private var backgroundRetryAttempt = 0
    private var generation = UUID()
    private var systemProgress: ComponentDownloadProgress?
    private var claudeProgress: ComponentDownloadProgress?
    private var expectedProgressCount = 0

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

        static func bundled(in paths: CCHPaths, bundle: Bundle,
                            beforeVMStart: (@Sendable () async throws -> Void)? = nil) throws -> Self {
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
                        provisioner: try LocalProvisioner(paths: paths, manifest: manifest, bundle: bundle,
                                                          beforeVMStart: beforeVMStart),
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
    private let idleGraceDelay: Duration
    private let onFinished: (Bool) -> Void
    private let onBackgroundFinished: ((Bool) -> Void)?
    var manifest: RuntimeManifest? { inputs?.manifest }

    convenience init(store: AccountStore, claudeCache: ClaudeCache, bundle: Bundle = .main,
                     canProvisionNow: @escaping @MainActor () -> Bool = { true },
                     retryDelays: [Duration] = BaseSetup.defaultBackgroundRetryDelays,
                     idleGraceDelay: Duration = .zero,
                     onBackgroundFinished: ((Bool) -> Void)? = nil,
                     onFinished: @escaping (Bool) -> Void) {
        self.init(store: store, claudeCache: claudeCache, inputs: try? .bundled(in: store.paths, bundle: bundle),
                  canProvisionNow: canProvisionNow, retryDelays: retryDelays, idleGraceDelay: idleGraceDelay,
                  onBackgroundFinished: onBackgroundFinished, onFinished: onFinished)
    }

    init(store: AccountStore, claudeCache: ClaudeCache, inputs: Inputs?,
         canProvisionNow: @escaping @MainActor () -> Bool = { true },
         retryDelays: [Duration] = BaseSetup.defaultBackgroundRetryDelays,
         idleGraceDelay: Duration = .zero,
         onBackgroundFinished: ((Bool) -> Void)? = nil,
         onFinished: @escaping (Bool) -> Void) {
        self.store = store
        self.claudeCache = claudeCache
        self.inputs = inputs
        self.canProvisionNow = canProvisionNow
        self.retryDelays = retryDelays
        self.idleGraceDelay = idleGraceDelay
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
    var isWorking: Bool {
        if work != nil { return true }
        if case .working = state { return true }
        return false
    }
    /// Silent background download, idle wait, backoff retry, or idle provisioning.
    var isBackgroundWorking: Bool {
        switch backgroundPhase {
        case .downloading, .waitingForIdle, .provisioning, .retryScheduled: return true
        case .idle, .pausedInsufficientDiskSpace, .failed: return false
        }
    }
    /// Any live task (foreground or background) that quit must cancel and drain, and that
    /// `discardResume()` must not race against.
    var hasActiveWork: Bool { work != nil || backgroundTask != nil || idleGraceTask != nil || browserDownload != nil || accountDownloads > 0 }
    private var browserDownload: Task<Void, Never>?

    /// One shared cache fill. No account lease, provisioning VM or start waiter.
    func cacheBrowserPackages(_ upgrade: AccountUpgrade) {
        guard !stopped, !downloadPaused, work == nil, browserDownload == nil else { return }
        browserDownload = Task(priority: .utility) {
            defer { browserDownload = nil }
            _ = try? await prepareUpgradePackages(upgrade)
        }
    }

    @Published private var accountDownloads = 0

    var upgradePackageRetryDelays: [Duration] {
        retryDelays == Self.defaultBackgroundRetryDelays ? Self.defaultForegroundUpgradeRetryDelays : retryDelays
    }

    /// The account start owns cancellation and drains this call before quitting.
    /// Protect its partial files from discard without starting base provisioning.
    func prepareUpgradePackages(_ upgrade: AccountUpgrade) async throws -> Bool {
        guard !stopped, let inputs, upgrade.manifest.diskID == inputs.manifest.diskID else { throw CancellationError() }
        guard upgrade.browserTarget != nil else { throw ProvisioningError.invalidComponents }
        accountDownloads += 1
        defer {
            accountDownloads -= 1
            refreshPartials()
        }
        return try await upgrade.preparePackages(using: inputs.downloader, retryDelays: upgradePackageRetryDelays) {
            !stopped && !downloadPaused && work == nil
        }
    }

    /// A provisioning VM whose stop was never confirmed still claims its staging media. That claim,
    /// not a lingering task, blocks account starts and re-provisioning until VZ stops it or cchouse quits.
    var provisioningMediaOccupied: Bool { MediaOccupancy.shared.occupies(store.paths.runDir) }

    var needsYieldForAccountStart: Bool {
        if provisioningMediaOccupied { return true }
        if backgroundPhase == .provisioning, !backgroundProvisioningVMReleased, backgroundTask != nil {
            return true
        }
        if idleGraceTask != nil { return true }
        if work != nil, foregroundStage == .drainingBackground || foregroundStage == .provisioning {
            return true
        }
        return false
    }
    var needsAttention: Bool {
        if case .failed = state { return true }
        return downloadPaused
    }
    private var pauseFile: URL { store.paths.runDir.appendingPathComponent("base-paused") }

    func start(allowNonForwardBaseReplacement: Bool = true) {
        guard !stopped, work == nil, !claudeCache.isWorking else { return }
        downloadFailed = false
        guard let inputs else {
            state = .failed("应用内置文件缺失，请重新安装 cchouse。", detail: nil)
            return
        }
        guard !provisioningMediaOccupied else {
            state = .failed(Self.unstoppedMessage, detail: nil)
            awaitMediaRelease()
            return
        }
        let manifest = inputs.manifest
        let systemNeeded: Bool
        if let installed = store.baseInfo {
            systemNeeded = allowNonForwardBaseReplacement
                ? installed.diskID != manifest.diskID
                : RuntimeFreshness.canAutoUpgrade(installed: installed, to: manifest)
        } else {
            systemNeeded = true
        }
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
        let drainingBackgroundVM = backgroundPhase == .provisioning && !backgroundProvisioningVMReleased && backgroundTask != nil
        let previousBackground = cancelBackgroundTask()

        let id = UUID()
        generation = id
        systemProgress = nil
        claudeProgress = nil
        expectedProgressCount = (systemNeeded ? 1 : 0) + (claudeNeeded ? 1 : 0)
        installFraction = nil
        claudeDownloading = claudeNeeded
        foregroundStage = drainingBackgroundVM ? .drainingBackground : .downloading
        work = Task {
            defer {
                if self.generation == id { self.foregroundStage = .idle }
            }
            await previousBackground?.value
            if self.generation == id { self.foregroundStage = .downloading }
            var succeeded = false
            do {
                try Task.checkCancellation()
                // The drained background VM may have gone unstopped while cancelling.
                guard !self.provisioningMediaOccupied else { throw ProvisioningError.stopUnconfirmed }
                let claude = try await Self.prepare(inputs, store: store, systemNeeded: systemNeeded, claudeNeeded: claudeNeeded,
                    systemProgress: downloadCallback(id, total: total, claude: false),
                    claudeProgress: downloadCallback(id, total: total, claude: true),
                    onProvisionStart: { [self] in
                        await MainActor.run {
                            guard self.generation == id else { return }
                            self.foregroundStage = .provisioning
                        }
                    },
                    onProvisionVMReleased: { [self] in
                        await MainActor.run {
                            guard self.generation == id else { return }
                            self.foregroundStage = .verifying
                        }
                    },
                    installProgress: { [self] progress in
                        DispatchQueue.main.async {
                            guard self.accepts(id) else { return }
                            if progress.stage == .verifying { self.foregroundStage = .verifying }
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
                if Task.isCancelled || error is CancellationError || error is ResourceBusyYield {
                    state = .idle
                } else {
                    let failure = Self.failure(error)
                    // A full disk surfaces as a plain file error, so the stage decides, except for an earlier VM that never stopped.
                    downloadFailed = error is ComponentDownloader.Failure || (downloading && !(error is ProvisioningError))
                    state = failure
                    if case .failed(let message, let detail) = failure {
                        NSLog("cchouse: runtime preparation failed: \(message) \(detail ?? "")")
                    }
                }
            }
            work = nil
            cancelling = false
            if provisioningMediaOccupied { awaitMediaRelease() }
            refreshPartials()
            onFinished(succeeded)
        }
        showProgress(total: total)
    }

    /// Starts silent background download + idle provisioning when an older usable base exists
    /// and the bundled manifest is a proven forward upgrade. Clears any legacy `run/base-paused`
    /// marker on this path (first-time setup with no usable base still honors `base-paused`).
    func startBackgroundIfNeeded() {
        guard !stopped, work == nil, backgroundTask == nil, let inputs else { return }
        guard let installed = store.baseInfo,
              RuntimeFreshness.canAutoUpgrade(installed: installed, to: inputs.manifest) else {
            preparedSystemComponents = nil
            backgroundPhase = .idle
            return
        }
        guard clearLegacyBackgroundPauseIfNeeded() else { return }
        if backgroundPhase == .waitingForIdle, let components = preparedSystemComponents {
            scheduleBackgroundProvisioningWhenIdle(inputs: inputs, components: components)
            return
        }
        backgroundRetryAttempt = 0
        backgroundFailureRetryableOnNetwork = false
        startBackgroundDownload(inputs: inputs)
    }

    /// Re-checks idle resource availability (and paused disk-space waits) when an account stops
    /// or an operation finishes.
    func notifyResourceAvailabilityChanged() {
        guard !stopped, !downloadPaused, work == nil, backgroundTask == nil, let inputs else { return }
        switch backgroundPhase {
        case .waitingForIdle:
            guard let components = preparedSystemComponents else { return }
            guard RuntimeFreshness.canAutoUpgrade(installed: store.baseInfo, to: inputs.manifest) else {
                preparedSystemComponents = nil
                backgroundPhase = .idle
                return
            }
            scheduleBackgroundProvisioningWhenIdle(inputs: inputs, components: components)
        case .pausedInsufficientDiskSpace(let required, _):
            guard RuntimeFreshness.canAutoUpgrade(installed: store.baseInfo, to: inputs.manifest) else {
                preparedSystemComponents = nil
                backgroundPhase = .idle
                return
            }
            let threshold = max(required, inputs.manifest.requiredFreeBytes)
            guard let available = try? inputs.freeBytes(store.paths.root), available >= threshold else { return }
            if let components = preparedSystemComponents {
                scheduleBackgroundProvisioningWhenIdle(inputs: inputs, components: components)
            } else {
                backgroundRetryAttempt = 0
                backgroundFailureRetryableOnNetwork = false
                startBackgroundDownload(inputs: inputs)
            }
        case .idle:
            guard canProvisionNow(),
                  RuntimeFreshness.canAutoUpgrade(installed: store.baseInfo, to: inputs.manifest) else { return }
            if let components = preparedSystemComponents {
                scheduleBackgroundProvisioningWhenIdle(inputs: inputs, components: components)
            } else {
                backgroundRetryAttempt = 0
                backgroundFailureRetryableOnNetwork = false
                startBackgroundDownload(inputs: inputs)
            }
        case .downloading, .provisioning, .retryScheduled, .failed:
            return
        }
    }

    /// Retries a failed, disk-space-paused, backoff-waiting, or idle background base update.
    /// Safe to call while accounts are running: downloads run without starting a VM, and
    /// provisioning automatically waits until all accounts are stopped.
    func retryBackgroundUpdate() {
        guard !stopped, work == nil, let inputs else { return }
        guard RuntimeFreshness.canAutoUpgrade(installed: store.baseInfo, to: inputs.manifest) else {
            preparedSystemComponents = nil
            backgroundPhase = .idle
            return
        }
        guard clearLegacyBackgroundPauseIfNeeded() else { return }
        switch backgroundPhase {
        case .downloading, .provisioning:
            return
        case .waitingForIdle:
            guard backgroundTask == nil else { return }
            if let components = preparedSystemComponents {
                scheduleBackgroundProvisioningWhenIdle(inputs: inputs, components: components)
            } else {
                backgroundRetryAttempt = 0
                backgroundFailureRetryableOnNetwork = false
                startBackgroundDownload(inputs: inputs)
            }
        case .retryScheduled:
            let previous = cancelBackgroundTask()
            startBackgroundDownload(inputs: inputs, after: previous)
        case .pausedInsufficientDiskSpace(let required, _):
            guard backgroundTask == nil else { return }
            let threshold = max(required, inputs.manifest.requiredFreeBytes)
            if let components = preparedSystemComponents {
                let available = (try? inputs.freeBytes(store.paths.root)) ?? 0
                guard available >= threshold else {
                    backgroundPhase = .pausedInsufficientDiskSpace(required: threshold, available: available)
                    return
                }
                scheduleBackgroundProvisioningWhenIdle(inputs: inputs, components: components)
            } else {
                backgroundRetryAttempt = 0
                backgroundFailureRetryableOnNetwork = false
                startBackgroundDownload(inputs: inputs)
            }
        case .failed, .idle:
            guard backgroundTask == nil else { return }
            backgroundRetryAttempt = 0
            backgroundFailureRetryableOnNetwork = false
            startBackgroundDownload(inputs: inputs)
        }
    }

    /// Preempts unfinished provisioning (background or foreground takeover, before VM release) so
    /// an account VM never competes with the 4 GB provisioning VM. Waits until the provisioning VM
    /// has stopped and released, and unconditionally exits `.provisioning` for the yielded task.
    /// Returns false when the VM's stop went unconfirmed: the caller must refuse its start.
    @discardableResult
    func yieldForAccountStart() async -> Bool {
        if let grace = idleGraceTask {
            grace.cancel()
            idleGraceTask = nil
            await grace.value
        }
        if let fg = work, foregroundStage == .drainingBackground || foregroundStage == .provisioning {
            fg.cancel()
            await fg.value
            return !provisioningMediaOccupied
        }
        guard backgroundPhase == .provisioning, !backgroundProvisioningVMReleased else { return !provisioningMediaOccupied }
        let components = preparedSystemComponents
        let yieldGen = UUID()
        backgroundGeneration = yieldGen
        let task = backgroundTask
        task?.cancel()
        await task?.value
        // Only the caller that still owns `yieldGen` transitions state out of `.provisioning`.
        guard backgroundGeneration == yieldGen else { return !provisioningMediaOccupied }
        backgroundProvisioningVMReleased = false
        if !stopped, !downloadPaused, work == nil, backgroundTask == nil, let components,
           let inputs, RuntimeFreshness.canAutoUpgrade(installed: store.baseInfo, to: inputs.manifest) {
            preparedSystemComponents = components
            backgroundPhase = .waitingForIdle
            // If the pending account start was cancelled while releasing, re-check idle proactively.
            if canProvisionNow() {
                scheduleBackgroundProvisioningWhenIdle(inputs: inputs, components: components)
            }
        } else {
            preparedSystemComponents = nil
            backgroundPhase = .idle
        }
        return !provisioningMediaOccupied
    }

    /// Once the unstopped provisioning VM finally stops, drop its orphaned staging and resume.
    /// During quit the staging stays for the next launch's cleanup.
    private func awaitMediaRelease() {
        guard !awaitingMediaRelease else { return }
        awaitingMediaRelease = true
        MediaOccupancy.shared.whenReleased(store.paths.runDir) { [weak self] in
            guard let self else { return }
            self.awaitingMediaRelease = false
            guard !self.stopped else { return }
            if !self.hasActiveWork { Self.cleanStaging(in: self.store.paths) }
            self.notifyResourceAvailabilityChanged()
        }
    }

    /// Wakes a backoff-scheduled or transient-network-failed background download when host
    /// connectivity returns. Never restarts local provisioning or permanent/checksum failures.
    func notifyNetworkRestored() {
        guard !stopped, !downloadPaused, work == nil, let inputs else { return }
        guard RuntimeFreshness.canAutoUpgrade(installed: store.baseInfo, to: inputs.manifest) else { return }
        switch backgroundPhase {
        case .retryScheduled:
            let previous = cancelBackgroundTask()
            startBackgroundDownload(inputs: inputs, after: previous)
        case .failed where backgroundFailureRetryableOnNetwork:
            backgroundRetryAttempt = 0
            backgroundFailureRetryableOnNetwork = false
            startBackgroundDownload(inputs: inputs)
        case .idle, .downloading, .waitingForIdle, .provisioning, .pausedInsufficientDiskSpace, .failed:
            break
        }
    }

    @discardableResult
    private func cancelBackgroundTask() -> Task<Void, Never>? {
        backgroundGeneration = UUID()
        idleGraceTask?.cancel()
        idleGraceTask = nil
        preparedSystemComponents = nil
        backgroundRetryAttempt = 0
        backgroundProvisioningVMReleased = false
        backgroundFailureRetryableOnNetwork = false
        let task = backgroundTask
        task?.cancel()
        backgroundPhase = .idle
        return task
    }

    private func scheduleBackgroundProvisioningWhenIdle(inputs: Inputs, components: PreparedSystemComponents) {
        guard !stopped, !downloadPaused, work == nil, backgroundTask == nil, canProvisionNow() else {
            backgroundPhase = .waitingForIdle
            return
        }
        guard !provisioningMediaOccupied else {
            preparedSystemComponents = components
            backgroundPhase = .waitingForIdle
            awaitMediaRelease()
            return
        }
        guard idleGraceDelay > .zero else {
            startBackgroundProvisioning(inputs: inputs, components: components)
            return
        }
        guard idleGraceTask == nil else { return }
        let delay = idleGraceDelay
        backgroundPhase = .waitingForIdle
        idleGraceTask = Task {
            defer { self.idleGraceTask = nil }
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, !self.stopped, !self.downloadPaused,
                  self.work == nil, self.backgroundTask == nil,
                  self.backgroundPhase == .waitingForIdle,
                  let ready = self.preparedSystemComponents,
                  RuntimeFreshness.canAutoUpgrade(installed: self.store.baseInfo, to: inputs.manifest),
                  self.canProvisionNow() else { return }
            self.startBackgroundProvisioning(inputs: inputs, components: ready)
        }
    }

    private func startBackgroundDownload(inputs: Inputs, after previous: Task<Void, Never>? = nil) {
        let id = UUID()
        let taskID = UUID()
        backgroundGeneration = id
        backgroundTaskID = taskID
        backgroundProvisioningVMReleased = false
        backgroundFailureRetryableOnNetwork = false
        backgroundPhase = .downloading
        backgroundTask = Task {
            defer { if self.backgroundTaskID == taskID { self.backgroundTask = nil } }
            await previous?.value
            guard !Task.isCancelled, !self.stopped, self.backgroundGeneration == id else { return }
            let manifest = inputs.manifest
            while !Task.isCancelled, !self.stopped, self.backgroundGeneration == id {
                guard RuntimeFreshness.canAutoUpgrade(installed: self.store.baseInfo, to: manifest) else {
                    self.preparedSystemComponents = nil
                    self.backgroundPhase = .idle
                    return
                }
                self.backgroundPhase = .downloading
                do {
                    try self.store.ensureLayout()
                    let components = try await inputs.downloader.prepareSystemComponents(manifest) { _ in }
                    try Task.checkCancellation()
                    guard !self.stopped, self.backgroundGeneration == id else { return }
                    self.backgroundRetryAttempt = 0
                    self.backgroundFailureRetryableOnNetwork = false
                    self.preparedSystemComponents = components
                    self.refreshPartials()
                    if self.backgroundTaskID == taskID { self.backgroundTask = nil }
                    self.scheduleBackgroundProvisioningWhenIdle(inputs: inputs, components: components)
                    return
                } catch is CancellationError {
                    if self.backgroundGeneration == id {
                        self.backgroundPhase = .idle
                        self.refreshPartials()
                    }
                    return
                } catch ComponentDownloader.Failure.insufficientDiskSpace(let required, let available) {
                    guard self.backgroundGeneration == id else { return }
                    self.backgroundFailureRetryableOnNetwork = false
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
                    let retryable = Self.isRetryableBackgroundDownloadError(error)
                    if retryable, self.backgroundRetryAttempt < self.retryDelays.count {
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
                    self.backgroundFailureRetryableOnNetwork = retryable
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
        guard !provisioningMediaOccupied else {
            preparedSystemComponents = components
            backgroundPhase = .waitingForIdle
            awaitMediaRelease()
            return
        }
        let id = UUID()
        let taskID = UUID()
        backgroundGeneration = id
        backgroundTaskID = taskID
        backgroundProvisioningVMReleased = false
        backgroundFailureRetryableOnNetwork = false
        backgroundPhase = .provisioning
        backgroundTask = Task {
            var shouldRecheckIdle = false
            defer {
                if self.backgroundTaskID == taskID { self.backgroundTask = nil }
                if self.backgroundGeneration == id { self.backgroundProvisioningVMReleased = false }
                if self.provisioningMediaOccupied { self.awaitMediaRelease() }
                if shouldRecheckIdle, !self.stopped, !self.downloadPaused, self.work == nil,
                   self.backgroundTask == nil, self.backgroundPhase == .waitingForIdle,
                   self.canProvisionNow() {
                    self.notifyResourceAvailabilityChanged()
                }
            }
            let manifest = inputs.manifest
            var succeeded = false
            do {
                try Task.checkCancellation()
                guard !self.stopped, RuntimeFreshness.canAutoUpgrade(installed: self.store.baseInfo, to: manifest) else {
                    self.preparedSystemComponents = nil
                    self.backgroundPhase = .idle
                    return
                }
                guard self.canProvisionNow() else {
                    self.backgroundPhase = .waitingForIdle
                    return
                }
                let available = try inputs.freeBytes(self.store.paths.root)
                guard available >= manifest.requiredFreeBytes else {
                    throw ComponentDownloader.Failure.insufficientDiskSpace(required: manifest.requiredFreeBytes, available: available)
                }
                try await Self.provisionAndCommit(inputs, store: self.store, components: components, onProgress: { [self] progress in
                    guard progress.stage == .verifying else { return }
                    DispatchQueue.main.async {
                        guard self.backgroundGeneration == id else { return }
                        self.backgroundProvisioningVMReleased = true
                    }
                }, onVMReleased: { [self] in
                    await MainActor.run {
                        guard self.backgroundGeneration == id else { return }
                        self.backgroundProvisioningVMReleased = true
                    }
                })
                try Task.checkCancellation()
                succeeded = true
                if self.backgroundGeneration == id {
                    self.preparedSystemComponents = nil
                    self.backgroundPhase = .idle
                }
            } catch is ResourceBusyYield {
                if self.backgroundGeneration == id {
                    // Resources became busy before VM start: keep verified components for next idle window.
                    self.preparedSystemComponents = components
                    self.backgroundPhase = .waitingForIdle
                    shouldRecheckIdle = true
                }
            } catch is CancellationError {
                if self.backgroundGeneration == id {
                    self.preparedSystemComponents = nil
                    self.backgroundPhase = .idle
                }
            } catch ComponentDownloader.Failure.insufficientDiskSpace(let required, let available) {
                if self.backgroundGeneration == id {
                    self.backgroundFailureRetryableOnNetwork = false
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
                    self.backgroundFailureRetryableOnNetwork = false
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
        _ inputs: Inputs, store: AccountStore, components: PreparedSystemComponents,
        onProgress: @escaping @Sendable (ProvisioningProgress) -> Void,
        onVMReleased: @escaping @Sendable () async -> Void
    ) async throws {
        let manifest = inputs.manifest
        let staging = store.paths.baseStagingDir(UUID())
        defer { removeStaging(staging) }
        let bin = try await inputs.guestBin.prepareGuestBin()
        try requireProvisioningMediaFree(store.paths)
        let result = try await inputs.provisioner.provision(components, stagingDir: staging, guestBinDir: bin,
                                                            progress: onProgress)
        guard result.succeeded else { throw ProvisioningError.invalidImage }
        await onVMReleased()
        try Task.checkCancellation()
        guard RuntimeFreshness.canAutoUpgrade(installed: store.baseInfo, to: manifest) else { return }
        try store.commitBaseStaging(staging, expectedDiskID: manifest.diskID, isCancelled: { Task.isCancelled })
        // A cache cleanup error cannot undo a disk already committed.
        try? await inputs.downloader.garbageCollect(retaining: manifest)
    }

    static func isRetryableBackgroundDownloadError(_ error: Error) -> Bool {
        switch error {
        case let failure as ComponentDownloader.Failure:
            return failure.isTransientNetworkFailure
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
        onProvisionStart: @escaping @Sendable () async -> Void,
        onProvisionVMReleased: @escaping @Sendable () async -> Void,
        installProgress: @escaping @Sendable (ProvisioningProgress) -> Void
    ) async throws -> PreparedClaudeComponent? {
        let manifest = inputs.manifest
        let staging = store.paths.baseStagingDir(UUID())
        defer { removeStaging(staging) }
        return try await withThrowingTaskGroup(of: Prepared.self) { group in
            if systemNeeded {
                group.addTask {
                    let components = try await inputs.downloader.prepareSystemComponents(manifest, progress: systemProgress)
                    await onProvisionStart()
                    let bin = try await inputs.guestBin.prepareGuestBin()
                    try requireProvisioningMediaFree(store.paths)
                    let result = try await inputs.provisioner.provision(components, stagingDir: staging, guestBinDir: bin,
                                                                progress: installProgress)
                    guard result.succeeded else { throw ProvisioningError.invalidImage }
                    await onProvisionVMReleased()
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
        // Each downloader first reports once its existing files are checked. Until then the sum is not real progress.
        guard samples.count == expectedProgressCount else {
            state = .working(title: installFraction == nil ? "正在下载…" : "正在安装…", detail: nil, fraction: installFraction)
            return
        }
        let bytes = samples.reduce(UInt64(0)) { $0 + $1.completedBytes }
        let rate = samples.reduce(0.0) { $0 + $1.bytesPerSecond }
        let switching = samples.contains(where: \.isSwitchingSource)
        let detail = DownloadProgress.preparationDetail(prepared: bytes, total: total, bytesPerSecond: rate)
        if let installFraction {
            state = .working(title: "正在安装…", detail: claudeDownloading
                             ? (switching ? "正在切换下载源… · \(detail)" : detail) : nil, fraction: installFraction)
        } else {
            let title = switching ? "正在切换下载源…" : "正在下载…"
            state = .working(title: title, detail: detail, fraction: total == 0 ? nil : Double(bytes) / Double(total))
        }
    }

    func cancel() {
        guard let work, !cancelling else { return }
        if installFraction == nil || claudeDownloading {
            do { try setPaused(true) }
            catch { NSLog("cchouse: runtime download pause could not be saved") }
        }
        pausing = downloading
        cancelling = true
        state = .working(title: pausing ? "正在暂停…" : "正在取消…", detail: nil, fraction: nil)
        work.cancel()
    }

    func stop() {
        stopped = true
        browserDownload?.cancel()
        cancelling = true
        work?.cancel()
        _ = cancelBackgroundTask()
    }

    func waitUntilStopped() async {
        while let task = work ?? backgroundTask ?? idleGraceTask ?? browserDownload {
            await task.value
        }
    }

    #if DEBUG
    func setStateForTesting(_ newState: State) { state = newState }
    #endif

    func discardResume() {
        guard !hasActiveWork else { return }
        do {
            try store.ensureLayout()
            try ComponentDownloader.discardPartials(in: store.paths)
            refreshPartials()
        } catch {
            downloadFailed = false
            state = .failed("无法清除未完成的下载，已下载完成的组件仍保留。", detail: nil)
        }
    }

    private func refreshPartials() {
        hasPartial = ComponentDownloader.hasPartials(in: store.paths)
    }

    private func clearLegacyBackgroundPauseIfNeeded() -> Bool {
        let markerExists = FileManager.default.fileExists(atPath: pauseFile.path)
        guard downloadPaused || markerExists else { return true }
        if markerExists {
            do {
                try store.ensureLayout()
                try FileManager.default.removeItem(at: pauseFile)
            } catch is DataLayout.Refusal {
                return false
            } catch CocoaError.fileNoSuchFile {
                // Already removed.
            } catch {
                NSLog("cchouse: legacy base-paused marker could not be removed")
            }
        }
        downloadPaused = false
        return true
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
        if value { browserDownload?.cancel() }
    }

    nonisolated static func cleanStaging(in paths: CCHPaths) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: paths.runDir, includingPropertiesForKeys: nil) else { return }
        for file in files where paths.isBaseStagingDirectory(file) {
            removeStaging(file)
        }
    }

    /// Checked immediately before any provisioning VM boots: never start one beside an unstopped VM.
    nonisolated static func requireProvisioningMediaFree(_ paths: CCHPaths) throws {
        if MediaOccupancy.shared.occupies(paths.runDir) { throw ProvisioningError.stopUnconfirmed }
    }

    /// Staging media stays in place while an unstopped VM may still write it.
    private nonisolated static func removeStaging(_ staging: URL) {
        guard !MediaOccupancy.shared.occupies(staging) else { return }
        try? FileManager.default.removeItem(at: staging)
    }

    nonisolated static let unstoppedMessage = "上次准备系统组件的虚拟机未能停止，请重启 cchouse 后重试。"

    private static func failure(_ error: Error) -> State {
        let message: String
        var detail: String?
        switch error {
        case ComponentDownloader.Failure.sourcesExhausted(let sources):
            message = "下载未完成，请稍后重试。"
            detail = sources.map { "\($0.host)（\($0.statusOrReason)）" }.joined(separator: "\n")
        case let error as ComponentDownloader.Failure:
            message = error.localizedDescription
        case ProvisioningError.stopUnconfirmed:
            message = unstoppedMessage
        case let error as ProvisioningError:
            message = "安装未完成，请重试。"
            detail = error.localizedDescription
        default:
            message = "准备未完成，请重试。"
            let error = error as NSError
            detail = Redactor.forCurrentUser.redact("\(error.domain) (\(error.code))")
        }
        return .failed(message, detail: detail)
    }
}

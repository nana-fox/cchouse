import CCHCore
import Combine
import CryptoKit
import XCTest
@testable import CCHouseKit

@MainActor
final class RuntimeSetupTests: XCTestCase {
    func testSetupCommitsVerifiedMediaAndInstallsPinnedClaude() async throws {
        let (store, cache, manifest, media) = try fixture()
        let worker = RuntimeWorker(store: store, media: media)
        let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
            manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
        )) { XCTAssertTrue($0) }
        setup.start()
        XCTAssertTrue(setup.isWorking)
        await setup.waitUntilStopped()
        XCTAssertEqual(setup.state, .idle)
        XCTAssertEqual(store.baseInfo?.diskID, manifest.diskID)
        XCTAssertEqual(cache.installedVersion, manifest.claudeCode.version)
        let events = await worker.events
        XCTAssertEqual(Set(events.prefix(2)), ["system", "claude"])
        XCTAssertEqual(Array(events.dropFirst(2)), ["guest-bin", "provision", "collect"])
        XCTAssertFalse(setup.hasPartial)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.runDir.path)
            .allSatisfy { !$0.hasPrefix(BaseManifest.stagingPrefix) })
    }

    func testCancelDrainsBeforeRetryAndPersistsAcrossRelaunch() async throws {
        let (store, cache, manifest, media) = try fixture()
        let worker = RuntimeWorker(store: store, media: media, suspended: true)
        let inputs = BaseSetup.Inputs(manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker)
        let setup = BaseSetup(store: store, claudeCache: cache, inputs: inputs) { XCTAssertFalse($0) }
        setup.start()
        let deadline = ContinuousClock.now + .seconds(2)
        while await worker.events.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let started = await worker.events
        XCTAssertEqual(Set(started), ["system", "claude"])
        XCTAssertTrue(setup.downloading)
        setup.cancel()
        XCTAssertEqual(setup.state, .working(title: "正在暂停…", detail: nil, fraction: nil))
        XCTAssertTrue(setup.downloading, "the disabled button keeps its label while pausing")
        setup.start()
        await setup.waitUntilStopped()
        XCTAssertFalse(setup.isWorking)
        XCTAssertNil(store.baseInfo)
        XCTAssertNil(cache.installedVersion)
        XCTAssertEqual(setup.state, .idle)
        let reopened = BaseSetup(store: store, claudeCache: cache, inputs: inputs) { _ in }
        XCTAssertTrue(reopened.downloadPaused)
        let events = await worker.events
        XCTAssertEqual(events.count, 2, "cancelling must drain both tasks before admitting retry")
    }

    /// Only the pure download stage reads as a pause. Installing, with or without Claude Code still downloading, stays a cancel.
    func testStoppingDuringInstallIsNotCalledAPause() async throws {
        for claudeDownloading in [false, true] {
            let (store, cache, manifest, media) = try fixture()
            let worker = RuntimeWorker(store: store, media: media, installHold: claudeDownloading ? .claudeAndInstall : .install)
            let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker)) { XCTAssertFalse($0) }
            var published: [Bool] = []
            let observer = setup.objectWillChange.sink { DispatchQueue.main.async { published.append(setup.downloading) } }
            defer { observer.cancel() }
            setup.start()
            XCTAssertTrue(setup.downloading)
            let deadline = ContinuousClock.now + .seconds(2)
            while true {
                let installing = await worker.events.contains("provision")
                if installing && published.last == false || ContinuousClock.now >= deadline { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(published.last, false, "the view is told that installing began, before any install progress")
            setup.cancel()
            XCTAssertEqual(setup.state, .working(title: "正在取消…", detail: nil, fraction: nil))
            XCTAssertFalse(setup.downloading)
            await setup.waitUntilStopped()
        }
    }

    func testOnlyADownloadFailureMentionsTheKeptPartial() async throws {
        let diskFull = CocoaError(.fileWriteOutOfSpace)
        let cases: [(error: any Error, installing: Bool, download: Bool)] = [
            (ComponentDownloader.Failure.sourcesExhausted([]), false, true),
            (diskFull, false, true),
            (diskFull, true, false),
            (ProvisioningError.invalidImage, true, false),
            (ProvisioningError.stopUnconfirmed, false, false),
        ]
        for (error, installing, download) in cases {
            let (store, cache, manifest, media) = try fixture()
            let partial = store.paths.downloadsPartDir.appendingPathComponent(String(repeating: "a", count: 64) + ".part")
            try FileManager.default.createDirectory(at: store.paths.downloadsPartDir, withIntermediateDirectories: true)
            try media.write(to: partial)
            let worker = RuntimeWorker(store: store, media: media, failure: error, failsInstalling: installing)
            let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker)) { XCTAssertFalse($0) }
            setup.start()
            await setup.waitUntilStopped()
            guard case .failed = setup.state else { return XCTFail("\(setup.state)") }
            XCTAssertTrue(setup.hasPartial)
            XCTAssertEqual(setup.downloading, download, "\(error), installing: \(installing)")
            setup.discardResume()
            XCTAssertFalse(setup.hasPartial, "the note follows the real partial")
        }
    }

    /// Issue #584: the fixed total reserves the larger Claude Code form and counts the cache, so it must not read as download traffic.
    func testPreparationTextCoversEveryDownloadPath() async throws {
        typealias Step = (done: Double, rate: Double, switching: Bool)
        let scenarios: [(name: String, system: Bool, claude: Bool, steps: [Step])] = [
            ("fresh", true, true, [(0, 0, false), (0.4, 12_400_000, false), (1, 0, false)]),
            ("all cached", true, true, [(1, 0, false)]),
            ("system only", true, false, [(0, 0, false), (0.5, 8_000_000, false), (1, 0, false)]),
            ("Claude Code only", false, true, [(0, 0, false), (0.5, 8_000_000, false), (1, 0, false)]),
            ("raw fallback", false, true, [(0.36, 9_000_000, false), (0.36, 0, true), (0.7, 9_000_000, false), (1, 0, false)]),
            ("resume", true, true, [(0.6, 0, false), (0.8, 5_000_000, false), (1, 0, false)]),
        ]
        for scenario in scenarios {
            let (store, cache, manifest, media) = try fixture()
            if !(scenario.system && scenario.claude) {
                let installer = RuntimeWorker(store: store, media: media)
                let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                    manifest: manifest, indexSize: 1, downloader: installer, provisioner: installer, guestBin: installer)) { _ in }
                setup.start()
                await setup.waitUntilStopped()
                XCTAssertEqual(setup.state, .idle, scenario.name)
                try FileManager.default.removeItem(at: scenario.system ? store.paths.baseDir : store.paths.claudeCacheDir)
            }
            let worker = RuntimeWorker(store: store, media: media, waitsForBoth: scenario.system && scenario.claude,
                                       steps: scenario.steps.map { .init(done: $0.done, rate: $0.rate, switching: $0.switching) })
            let inputs = BaseSetup.Inputs(manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker)
            let setup = BaseSetup(store: store, claudeCache: ClaudeCache(paths: store.paths), inputs: inputs) { XCTAssertTrue($0, scenario.name) }
            var states: [BaseSetup.State] = []
            let observer = setup.$state.sink { states.append($0) }
            defer { observer.cancel() }
            setup.start()
            await setup.waitUntilStopped()
            let events = await worker.events
            XCTAssertEqual([events.contains("system"), events.contains("claude")], [scenario.system, scenario.claude], scenario.name)

            let total = try inputs.total(system: scenario.system, claude: scenario.claude)
            let totalMB = Int((Double(total) / 1_000_000).rounded())
            XCTAssertEqual(states.first { $0 != .idle }, .working(title: "正在下载…", detail: nil, fraction: nil),
                           "\(scenario.name): no numbers before the existing files are checked")
            var last = (prepared: -1, fraction: -1.0)
            var details = 0
            for case .working(let title, let detail?, let fraction?) in states where title != "正在安装…" {
                let match = try XCTUnwrap(detail.wholeMatch(of: #/已准备 (<1|\d+) / (\d+) MB（实际下载通常更少） · 下载速度 \d+\.\d MB/s/#),
                                          "\(scenario.name): \(detail)")
                let prepared = Int(match.1) ?? 0
                XCTAssertEqual(Int(match.2), totalMB, scenario.name)
                XCTAssertGreaterThanOrEqual(fraction, scenario.steps[0].done - 0.001, "\(scenario.name): \(detail)")
                XCTAssertGreaterThanOrEqual(prepared, last.prepared, scenario.name)
                XCTAssertGreaterThanOrEqual(fraction, last.fraction, scenario.name)
                XCTAssertLessThanOrEqual(fraction, 1, scenario.name)
                XCTAssertEqual(prepared == totalMB, fraction == 1, "\(scenario.name): \(detail)")
                last = (prepared, fraction)
                details += 1
            }
            XCTAssertGreaterThan(details, 0, scenario.name)
            XCTAssertEqual(last.fraction, 1, scenario.name)
            XCTAssertEqual(states.contains { if case .working("正在切换下载源…", _, _) = $0 { return true }; return false },
                           scenario.steps.contains(where: \.switching), scenario.name)
        }
    }

    func testPreparationTextShowsTheFullAmountOnlyOnceVerified() {
        func text(_ prepared: UInt64, _ total: UInt64 = 1_031_400_000, rate: Double = 0) -> String {
            DownloadProgress.preparationDetail(prepared: prepared, total: total, bytesPerSecond: rate)
        }
        XCTAssertEqual(text(211_000_000, rate: 12_400_000), "已准备 211 / 1031 MB（实际下载通常更少） · 下载速度 12.4 MB/s")
        XCTAssertEqual(text(0), "已准备 0 / 1031 MB（实际下载通常更少） · 下载速度 0.0 MB/s")
        XCTAssertEqual(text(1), "已准备 <1 / 1031 MB（实际下载通常更少） · 下载速度 0.0 MB/s")
        XCTAssertEqual(text(1_031_399_999), "已准备 1030 / 1031 MB（实际下载通常更少） · 下载速度 0.0 MB/s")
        XCTAssertEqual(text(1_031_400_000), "已准备 1031 / 1031 MB（实际下载通常更少） · 下载速度 0.0 MB/s")
    }

    private func fixture() throws -> (AccountStore, ClaudeCache, RuntimeManifest, Data) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runtime-setup-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let media = Data("fixture binary".utf8)
        let hash = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
        var data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var claude = try XCTUnwrap(data["claude_code"] as? [String: Any])
        claude["raw_sha256"] = hash
        claude["raw_size_bytes"] = media.count
        data["claude_code"] = claude
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: JSONSerialization.data(withJSONObject: data))
        return (store, ClaudeCache(paths: paths), manifest, media)
    }

    func testPauseAndDiscardKeepVerifiedComponents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runtime-setup-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let marker = paths.runDir.appendingPathComponent("base-paused")
        try FileOps.writeAtomically(Data("paused\n".utf8), to: marker, mode: 0o600)
        for directory in [paths.downloadsPartDir, paths.downloadsSHA256Dir] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let hash = String(repeating: "a", count: 64)
        let partial = paths.downloadsPartDir.appendingPathComponent(hash + ".part")
        let verified = paths.downloadsSHA256Dir.appendingPathComponent(hash)
        let sentinel = paths.downloadsPartDir.appendingPathComponent("sentinel")
        let bytes = Data("fixture".utf8)
        for file in [partial, verified, sentinel] { try bytes.write(to: file) }
        let setup = BaseSetup(store: store, claudeCache: ClaudeCache(paths: paths)) { _ in }
        XCTAssertTrue(setup.downloadPaused)
        XCTAssertTrue(setup.hasPartial)
        setup.discardResume()
        XCTAssertTrue(setup.downloadPaused)
        XCTAssertFalse(setup.hasPartial)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertEqual(try Data(contentsOf: verified), bytes)
        XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
    }

    func testClaudeCodeSettingsSubtitle() {
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.idle, installed: "2.1.334"), "当前版本 2.1.334")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.idle, installed: nil), "未下载")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.working(title: "正在下载", detail: "12 / 140 MB", fraction: 0.1), installed: nil),
                       "正在下载 · 12 / 140 MB")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.working(title: "正在校验", detail: nil, fraction: nil), installed: "2.1.334"), "正在校验")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.failed("网络不可用", detail: nil), installed: nil), "网络不可用")
    }
}


private actor RuntimeWorker: ComponentDownloaderProtocol, LocalProvisionerProtocol, GuestBinProviding {
    let store: AccountStore
    let media: Data
    let suspended: Bool
    struct Step: Sendable {
        let done: Double
        let rate: Double
        let switching: Bool
    }
    enum InstallHold { case install, claudeAndInstall }
    private let installHold: InstallHold?
    private let failure: (any Error)?
    private let failsInstalling: Bool
    private let waitsForBoth: Bool
    private let steps: [Step]
    var events: [String] = []
    private var preparedManifest: RuntimeManifest?

    init(store: AccountStore, media: Data, suspended: Bool = false, waitsForBoth: Bool = true, steps: [Step] = [],
         installHold: InstallHold? = nil, failure: (any Error)? = nil, failsInstalling: Bool = false) {
        self.failsInstalling = failsInstalling
        self.installHold = installHold
        self.failure = failure
        self.waitsForBoth = waitsForBoth
        self.steps = steps
        self.store = store
        self.media = media
        self.suspended = suspended
    }

    /// `budget` is this component's share of the fixed total; like the real downloader, only the last step reaches it.
    private func report(_ budget: UInt64, to progress: @Sendable (ComponentDownloadProgress) -> Void) {
        for step in steps {
            progress(.init(stage: .downloading, totalBytes: budget, completedBytes: UInt64(Double(budget) * step.done),
                           bytesPerSecond: step.rate, isSwitchingSource: step.switching, isResumeProgressConfirmed: true))
        }
    }

    func prepareUpgradePackages(_ upgrade: AccountUpgrade, allowDownload: Bool) async throws -> Bool {
        XCTFail("No account upgrade expected during initial setup")
        return false
    }

    func prepareSystemComponents(_ manifest: RuntimeManifest,
        progress: @escaping @Sendable (ComponentDownloadProgress) -> Void) async throws -> PreparedSystemComponents {
        events.append("system")
        preparedManifest = manifest
        if suspended {
            do { try await Task.sleep(for: .seconds(30)) }
            catch {
                progress(.init(stage: .verifying, totalBytes: 10, completedBytes: 10, bytesPerSecond: 0,
                               isSwitchingSource: false, isResumeProgressConfirmed: true))
                throw error
            }
        }
        // Meet the other downloader so this test fails if the two become serial again.
        let deadline = ContinuousClock.now + .seconds(2)
        while waitsForBoth, !events.contains("claude"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard !waitsForBoth || events.contains("claude") else { throw RuntimeError("Claude download did not start in parallel") }
        if let failure, !failsInstalling { throw failure }
        report(manifest.debianImage.sizeBytes + 1 + manifest.debPackages.reduce(0) { $0 + $1.sizeBytes }, to: progress)
        return .init(debianImage: store.paths.root, packagesIndex: store.paths.root, debPackages: [:])
    }

    func prepareClaudeCode(_ manifest: RuntimeManifest,
        progress: @escaping @Sendable (ComponentDownloadProgress) -> Void) async throws -> PreparedClaudeComponent {
        events.append("claude")
        if suspended || installHold == .claudeAndInstall { try await Task.sleep(for: .seconds(30)) }
        report(max(manifest.claudeCode.zstSizeBytes, manifest.claudeCode.rawSizeBytes), to: progress)
        let file = store.paths.root.appendingPathComponent("pinned-claude")
        try FileOps.writeAtomically(media, to: file, mode: 0o600)
        return .raw(file)
    }

    func prepareGuestBin() async throws -> URL {
        events.append("guest-bin")
        return store.paths.guestBinDir
    }

    func provision(_ components: PreparedSystemComponents, stagingDir: URL, guestBinDir: URL,
        progress: @escaping @Sendable (ProvisioningProgress) -> Void) async throws -> ProvisioningResult {
        events.append("provision")
        if let failure, failsInstalling { throw failure }
        if installHold != nil { try await Task.sleep(for: .seconds(30)) }
        XCTAssertEqual(guestBinDir, store.paths.guestBinDir)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let hash = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        let manifest = try XCTUnwrap(preparedManifest)
        for name in [BaseManifest.diskName, BaseManifest.efiName] {
            try media.write(to: stagingDir.appendingPathComponent(name))
        }
        try BaseManifest(version: manifest.manifestVersion, diskID: manifest.diskID, diskSHA256: hash,
                         diskSize: UInt64(media.count), efiSHA256: hash).encoded()
            .write(to: stagingDir.appendingPathComponent(BaseManifest.manifestName))
        return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
    }

    func garbageCollect(retaining manifest: RuntimeManifest) async throws {
        XCTAssertEqual(store.baseInfo?.diskID, manifest.diskID)
        events.append("collect")
    }
}

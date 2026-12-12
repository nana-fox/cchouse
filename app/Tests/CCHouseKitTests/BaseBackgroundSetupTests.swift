import AppKit
import CCHCore
import CryptoKit
import XCTest
@testable import CCHouseKit

@MainActor
final class BaseBackgroundSetupTests: XCTestCase {
    func testBackgroundDownloadAllowsAccountStartCreateAndClaudeUpdate() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendDownload: true)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
        defer { dispose(model, rt, root) }

        model.prepareRuntimeOnFirstWindow()
        try await waitUntil { await worker.downloadCalls == 1 }

        XCTAssertEqual(model.baseSetup.backgroundPhase, .downloading)
        XCTAssertFalse(model.baseSetup.isWorking, "background download must not set foreground isWorking")
        XCTAssertTrue(model.baseSetup.hasActiveWork)

        // Existing account can start during background download.
        XCTAssertFalse(rt.preparationBlocksStart())
        XCTAssertNil(rt.powerControl.startRefusal)

        // New account creation is allowed during background download and uses the old template.
        XCTAssertTrue(model.canCreateAccount)
        XCTAssertTrue(model.canShowAccountEntry(.new))
        let createdID = try XCTUnwrap(AccountID("during-download"))
        let created = try model.store.create(id: createdID, displayName: "下载期间新建", tier: .standard,
                                             network: .offline, node: nil, secret: nil, probe: nil)
        XCTAssertEqual(created.baseDiskID, oldDiskID)

        // Claude Code update is not blocked by background base download.
        XCTAssertFalse(model.claudeCache.isWorking)
        model.downloadClaudeCode()
        XCTAssertTrue(model.claudeCache.isWorking)
        model.cancelClaudeCode()

        model.baseSetup.stop()
        await model.baseSetup.waitUntilStopped()
        XCTAssertEqual(model.store.baseInfo?.diskID, oldDiskID)
    }

    func testBackgroundWaitsForIdleThenProvisionsAndCommitsWhileAccountRunning() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendProvision: true)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
        defer { dispose(model, rt, root) }

        // Running account delays offline provisioning until resources are idle.
        boot(rt)
        model.prepareRuntimeOnFirstWindow()
        try await waitUntil { model.baseSetup.backgroundPhase == .waitingForIdle }
        let provisionCountWhileBusy = await worker.provisionCalls
        XCTAssertEqual(provisionCountWhileBusy, 0)

        // Once the account stops, idle provisioning begins.
        rt.teardown(error: nil)
        XCTAssertEqual(rt.vmState, .stopped)
        try await waitUntil { await worker.provisionCalls == 1 }
        XCTAssertEqual(model.baseSetup.backgroundPhase, .provisioning)

        // Starting an account while provisioning is in flight is allowed and does not block commit.
        XCTAssertFalse(rt.preparationBlocksStart())
        boot(rt)
        XCTAssertEqual(rt.vmState, .running)

        // Allow provisioning to complete and commit atomically while rt is still running.
        await worker.releaseProvision()
        try await waitUntil { model.baseSetup.backgroundPhase == .idle && !model.baseSetup.hasActiveWork }

        XCTAssertEqual(model.store.baseInfo?.diskID, newDiskID)
        XCTAssertEqual(model.baseInfo?.diskID, newDiskID)
        XCTAssertFalse(model.baseUpdateAvailable)
        XCTAssertEqual(rt.vmState, .running, "committing new base must not interrupt running account")
        XCTAssertEqual(rt.config.baseDiskID, oldDiskID)

        // Newly created account after commit clones the new template.
        let freshID = try XCTUnwrap(AccountID("after-commit"))
        let fresh = try model.store.create(id: freshID, displayName: "提交后新建", tier: .standard,
                                           network: .offline, node: nil, secret: nil, probe: nil)
        XCTAssertEqual(fresh.baseDiskID, newDiskID)
        let collectCalls = await worker.collectCalls
        XCTAssertEqual(collectCalls, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: model.store.paths.runDir.path)
            .allSatisfy { !$0.hasPrefix(BaseManifest.stagingPrefix) })
    }

    func testBackgroundCorruptDownloadAndProvisionPreserveOldBase() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)

        // Case 1: corrupt download / cache validation failure.
        do {
            let worker = ControlledBackgroundWorker(newDiskID: newDiskID,
                                                    downloadError: ComponentDownloader.Failure.invalidCacheEntry)
            let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID)
            defer { try? FileManager.default.removeItem(at: root) }
            let beforeDisk = try Data(contentsOf: store.paths.baseDir.appendingPathComponent(BaseManifest.diskName))
            let beforeEfi = try Data(contentsOf: store.paths.baseDir.appendingPathComponent(BaseManifest.efiName))

            let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
            ), retryDelays: [.milliseconds(10)]) { _ in }
            setup.startBackgroundIfNeeded()
            await setup.waitUntilStopped()

            if case .failed = setup.backgroundPhase {} else {
                XCTFail("expected failed phase, got \(setup.backgroundPhase)")
            }
            XCTAssertEqual(store.baseInfo?.diskID, oldDiskID)
            XCTAssertEqual(try Data(contentsOf: store.paths.baseDir.appendingPathComponent(BaseManifest.diskName)), beforeDisk)
            XCTAssertEqual(try Data(contentsOf: store.paths.baseDir.appendingPathComponent(BaseManifest.efiName)), beforeEfi)
        }

        // Case 2: provisioning fails integrity / completion check.
        do {
            let worker = ControlledBackgroundWorker(newDiskID: newDiskID, corruptProvision: true)
            let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID)
            defer { try? FileManager.default.removeItem(at: root) }
            let beforeDisk = try Data(contentsOf: store.paths.baseDir.appendingPathComponent(BaseManifest.diskName))

            let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
            ), retryDelays: [.milliseconds(10)]) { _ in }
            setup.startBackgroundIfNeeded()
            await setup.waitUntilStopped()

            if case .failed = setup.backgroundPhase {} else {
                XCTFail("expected failed phase, got \(setup.backgroundPhase)")
            }
            XCTAssertEqual(store.baseInfo?.diskID, oldDiskID)
            XCTAssertEqual(try Data(contentsOf: store.paths.baseDir.appendingPathComponent(BaseManifest.diskName)), beforeDisk)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.runDir.path)
                .allSatisfy { !$0.hasPrefix(BaseManifest.stagingPrefix) })
        }
    }

    func testBackgroundCancelPreservesOldBase() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendProvision: true)
        let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID)
        defer { try? FileManager.default.removeItem(at: root) }
        let beforeDisk = try Data(contentsOf: store.paths.baseDir.appendingPathComponent(BaseManifest.diskName))

        let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
            manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
        )) { _ in }
        setup.startBackgroundIfNeeded()
        try await waitUntil { await worker.provisionCalls == 1 }
        XCTAssertEqual(setup.backgroundPhase, .provisioning)

        setup.cancelBackground()
        await setup.waitUntilStopped()

        XCTAssertEqual(setup.backgroundPhase, .idle)
        XCTAssertFalse(setup.hasActiveWork)
        XCTAssertEqual(store.baseInfo?.diskID, oldDiskID)
        XCTAssertEqual(try Data(contentsOf: store.paths.baseDir.appendingPathComponent(BaseManifest.diskName)), beforeDisk)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.runDir.path)
            .allSatisfy { !$0.hasPrefix(BaseManifest.stagingPrefix) })
    }

    func testBackgroundNetworkFailureBacksOffAndRecoversOnNetworkRestored() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, transientDownloadFailures: 2)
        let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID)
        defer { try? FileManager.default.removeItem(at: root) }

        let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
            manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
        ), retryDelays: [.milliseconds(20), .seconds(60)]) { _ in }

        setup.startBackgroundIfNeeded()
        // Attempt 1 fails -> 20ms backoff -> attempt 2 fails -> 60s backoff.
        try await waitUntil { setup.backgroundPhase == .retryScheduled(attempt: 2) }
        let attemptsBeforeRecovery = await worker.downloadCalls
        XCTAssertEqual(attemptsBeforeRecovery, 2)
        XCTAssertEqual(store.baseInfo?.diskID, oldDiskID)

        // Network recovery wakes the 60s backoff immediately and finishes commit.
        setup.notifyNetworkRestored()
        try await waitUntil { setup.backgroundPhase == .idle && !setup.hasActiveWork }
        let totalAttempts = await worker.downloadCalls
        XCTAssertEqual(totalAttempts, 3)
        XCTAssertEqual(store.baseInfo?.diskID, newDiskID)
    }

    func testBackgroundInsufficientDiskSpacePausesWithoutSpinRetrying() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)

        // Case 1: insufficient space reported by downloader.
        do {
            let worker = ControlledBackgroundWorker(
                newDiskID: newDiskID,
                downloadError: ComponentDownloader.Failure.insufficientDiskSpace(required: 20_000_000_000, available: 5_000_000_000)
            )
            let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID)
            defer { try? FileManager.default.removeItem(at: root) }

            let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
            ), retryDelays: [.milliseconds(10)]) { _ in }
            setup.startBackgroundIfNeeded()
            await setup.waitUntilStopped()

            XCTAssertEqual(setup.backgroundPhase, .pausedInsufficientDiskSpace(required: 20_000_000_000, available: 5_000_000_000))
            try await Task.sleep(for: .milliseconds(50))
            let attempts = await worker.downloadCalls
            XCTAssertEqual(attempts, 1, "disk space pause must not spin-retry")
            XCTAssertEqual(store.baseInfo?.diskID, oldDiskID)
        }

        // Case 2: disk space drops below requirement before provisioning starts.
        do {
            let worker = ControlledBackgroundWorker(newDiskID: newDiskID)
            let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID)
            defer { try? FileManager.default.removeItem(at: root) }

            let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker,
                freeBytes: { _ in 1_000_000_000 }
            )) { _ in }
            setup.startBackgroundIfNeeded()
            await setup.waitUntilStopped()

            XCTAssertEqual(setup.backgroundPhase, .pausedInsufficientDiskSpace(
                required: manifest.requiredFreeBytes, available: 1_000_000_000
            ))
            let provisions = await worker.provisionCalls
            XCTAssertEqual(provisions, 0)
            XCTAssertEqual(store.baseInfo?.diskID, oldDiskID)
        }
    }

    func testFirstTimeSetupStillAutoStartsAndBlocksUntilBaseReady() async throws {
        let newDiskID = String(repeating: "3", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendDownload: true)
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("base-bg-fresh-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let model = try AppModel(
            paths: paths, secrets: MemorySecretStore(),
            baseSetupInputs: .init(manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker)
        )
        defer {
            model.baseSetup.stop()
            model.shutdownControl()
            try? FileManager.default.removeItem(at: root)
        }

        XCTAssertTrue(model.baseNeedsSetup)
        XCTAssertTrue(model.showsSetupPage)
        XCTAssertFalse(model.canCreateAccount)

        model.prepareRuntimeOnFirstWindow()
        XCTAssertTrue(model.baseSetup.isWorking)
        XCTAssertTrue(model.baseBlocksAccountActions)
        XCTAssertFalse(model.canCreateAccount)

        model.baseSetup.stop()
        await model.baseSetup.waitUntilStopped()
    }

    // MARK: - Fixtures

    private func makeManifest(diskID: String) throws -> RuntimeManifest {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
        var data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        data["disk_id"] = diskID
        return try JSONDecoder().decode(RuntimeManifest.self, from: JSONSerialization.data(withJSONObject: data))
    }

    private func commitFixtureBase(in store: AccountStore, diskID: String, payload: String = "old-base-disk") throws {
        let staging = store.paths.baseStagingDir(UUID())
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let bytes = Data(payload.utf8)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        try bytes.write(to: staging.appendingPathComponent(BaseManifest.diskName))
        try bytes.write(to: staging.appendingPathComponent(BaseManifest.efiName))
        try BaseManifest(version: "0.1.27", diskID: diskID, diskSHA256: hash,
                         diskSize: UInt64(bytes.count), efiSHA256: hash).encoded()
            .write(to: staging.appendingPathComponent(BaseManifest.manifestName))
        try store.commitBaseStaging(staging, expectedDiskID: diskID, isCancelled: { false })
    }

    private func installFixtureClaude(in paths: CCHPaths) throws {
        let version = "2.1.334"
        let versionDir = paths.claudeVersionsDir.appendingPathComponent(version, isDirectory: true)
        try FileManager.default.createDirectory(at: versionDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let bin = versionDir.appendingPathComponent("claude")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bin.path)
        try Data("\(version)\n".utf8).write(to: paths.claudeCurrentFile)
    }

    private func makeStoreFixture(oldDiskID: String) throws -> (AccountStore, ClaudeCache, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("base-bg-store-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        try commitFixtureBase(in: store, diskID: oldDiskID)
        try installFixtureClaude(in: paths)
        return (store, ClaudeCache(paths: paths), root)
    }

    private func makeModelFixture(oldDiskID: String, manifest: RuntimeManifest,
                                  worker: ControlledBackgroundWorker) throws -> (AppModel, AccountRuntime, URL) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("base-bg-model-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        try commitFixtureBase(in: store, diskID: oldDiskID)
        try installFixtureClaude(in: paths)
        let id = try XCTUnwrap(AccountID("existing"))
        _ = try store.create(id: id, displayName: "已有账号", tier: .standard,
                             network: .offline, node: nil, secret: nil, probe: nil)
        let inputs = BaseSetup.Inputs(manifest: manifest, indexSize: 1,
                                      downloader: worker, provisioner: worker, guestBin: worker)
        let model = try AppModel(paths: paths, secrets: MemorySecretStore(), baseSetupInputs: inputs)
        let rt = try XCTUnwrap(model.runtime(id))
        return (model, rt, root)
    }

    private func boot(_ rt: AccountRuntime) {
        let vm = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: vm, desktopReady: true)
    }

    private func dispose(_ model: AppModel, _ rt: AccountRuntime, _ root: URL) {
        model.baseSetup.stop()
        model.cancelClaudeCode()
        model.shutdownControl()
        rt.teardown(error: nil)
        try? FileManager.default.removeItem(at: root)
    }

    private func waitUntil(timeout: Duration = .seconds(3), _ condition: @escaping @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !(await condition()) {
            if ContinuousClock.now >= deadline {
                XCTFail("timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor ControlledBackgroundWorker: ComponentDownloaderProtocol, LocalProvisionerProtocol, GuestBinProviding {
    let newDiskID: String
    let suspendDownload: Bool
    let suspendProvision: Bool
    let downloadError: Error?
    let corruptProvision: Bool
    var transientDownloadFailures: Int

    var downloadCalls = 0
    var provisionCalls = 0
    var collectCalls = 0
    private var provisionContinuation: CheckedContinuation<Void, Error>?
    private var provisionReleased = false

    init(newDiskID: String, suspendDownload: Bool = false, suspendProvision: Bool = false,
         downloadError: Error? = nil, corruptProvision: Bool = false, transientDownloadFailures: Int = 0) {
        self.newDiskID = newDiskID
        self.suspendDownload = suspendDownload
        self.suspendProvision = suspendProvision
        self.downloadError = downloadError
        self.corruptProvision = corruptProvision
        self.transientDownloadFailures = transientDownloadFailures
    }

    func releaseProvision() {
        provisionReleased = true
        provisionContinuation?.resume()
        provisionContinuation = nil
    }

    func prepareSystemComponents(_ manifest: RuntimeManifest,
        progress: @escaping @Sendable (ComponentDownloadProgress) -> Void) async throws -> PreparedSystemComponents {
        downloadCalls += 1
        if suspendDownload {
            try await Task.sleep(for: .seconds(30))
        }
        if transientDownloadFailures > 0 {
            transientDownloadFailures -= 1
            throw ComponentDownloader.Failure.sourcesExhausted([.init(host: "deb.debian.org", statusOrReason: "离线")])
        }
        if let downloadError { throw downloadError }
        let placeholder = URL(fileURLWithPath: "/tmp")
        return .init(debianImage: placeholder, packagesIndex: placeholder, debPackages: [:])
    }

    func prepareClaudeCode(_ manifest: RuntimeManifest,
        progress: @escaping @Sendable (ComponentDownloadProgress) -> Void) async throws -> PreparedClaudeComponent {
        if suspendDownload {
            try await Task.sleep(for: .seconds(30))
        }
        return .raw(URL(fileURLWithPath: "/tmp/unused"))
    }

    func prepareGuestBin() async throws -> URL {
        URL(fileURLWithPath: "/tmp")
    }

    func provision(_ components: PreparedSystemComponents, stagingDir: URL, guestBinDir: URL,
        progress: @escaping @Sendable (ProvisioningProgress) -> Void) async throws -> ProvisioningResult {
        provisionCalls += 1
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        if suspendProvision && !provisionReleased {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    if provisionReleased {
                        c.resume()
                    } else if Task.isCancelled {
                        c.resume(throwing: CancellationError())
                    } else {
                        provisionContinuation = c
                    }
                }
            } onCancel: {
                Task { await self.cancelProvisionWaiter() }
            }
        }
        if corruptProvision {
            return .init(sawCompletionMarker: false, scriptExitCode: 1, didShutDownCleanly: true)
        }
        let media = Data("new-base-disk-\(newDiskID)".utf8)
        let hash = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        for name in [BaseManifest.diskName, BaseManifest.efiName] {
            try media.write(to: stagingDir.appendingPathComponent(name))
        }
        try BaseManifest(version: "0.1.28", diskID: newDiskID, diskSHA256: hash,
                         diskSize: UInt64(media.count), efiSHA256: hash).encoded()
            .write(to: stagingDir.appendingPathComponent(BaseManifest.manifestName))
        return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
    }

    private func cancelProvisionWaiter() {
        provisionContinuation?.resume(throwing: CancellationError())
        provisionContinuation = nil
    }

    func garbageCollect(retaining manifest: RuntimeManifest) async throws {
        collectCalls += 1
    }
}

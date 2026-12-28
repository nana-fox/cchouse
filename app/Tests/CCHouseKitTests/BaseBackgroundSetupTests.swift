import AppKit
import CCHCore
import CryptoKit
import Network
import XCTest
@testable import CCHouseKit

@MainActor
final class BaseBackgroundSetupTests: XCTestCase {
    // MARK: - Core background download & non-blocking account operations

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
        let created = try model.store.create(id: createdID, displayName: "下载期间新建",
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

    // MARK: - P1-1: Account start preempts unfinished provisioning (3 timings)

    func testAccountStartPreemptsProvisioningDuringExtractionAndContinuesAutomatically() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendStage: .extractingImage,
                                                delayCancelRelease: true)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
        defer { dispose(model, rt, root) }

        model.prepareRuntimeOnFirstWindow()
        try await waitUntil { await worker.provisionCalls == 1 }
        XCTAssertEqual(model.baseSetup.backgroundPhase, .provisioning)
        XCTAssertTrue(model.baseSetup.needsYieldForAccountStart)

        var startContinued = false
        var phaseAtContinue: BaseSetup.BackgroundPhase?
        var releasedBeforeContinue = false
        rt.start { _ in
            startContinued = true
            phaseAtContinue = model.baseSetup.backgroundPhase
            Task { @MainActor in
                releasedBeforeContinue = await worker.cancelReleased
            }
            // Simulate the account VM running so idle provisioning stays parked in waitingForIdle.
            self.boot(rt)
        }
        // Account start immediately enters starting state and waits for extraction to cancel & release.
        XCTAssertEqual(rt.vmState, .starting)
        XCTAssertFalse(startContinued)
        try await waitUntil { await worker.provisionCancelled }
        XCTAssertFalse(startContinued, "account start must wait until cancelled provisioning finishes cleanup")

        // Release extraction cleanup -> account start continues automatically without a second click.
        await worker.releaseCancel()
        try await waitUntil { startContinued }
        try await waitUntil { releasedBeforeContinue }
        XCTAssertEqual(phaseAtContinue, .waitingForIdle, "verified downloads stay ready for next idle window")
        XCTAssertEqual(model.baseSetup.backgroundPhase, .waitingForIdle)
        XCTAssertEqual(model.store.baseInfo?.diskID, oldDiskID)
    }

    func testAccountStartPreemptsProvisioningDuringVMRunAndContinuesAutomatically() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendStage: .installingPackages,
                                                delayCancelRelease: true)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
        defer { dispose(model, rt, root) }

        model.prepareRuntimeOnFirstWindow()
        try await waitUntil { await worker.provisionCalls == 1 }
        XCTAssertEqual(model.baseSetup.backgroundPhase, .provisioning)
        XCTAssertTrue(model.baseSetup.needsYieldForAccountStart)

        var startContinued = false
        var phaseAtContinue: BaseSetup.BackgroundPhase?
        rt.start { _ in
            startContinued = true
            phaseAtContinue = model.baseSetup.backgroundPhase
            self.boot(rt)
        }
        XCTAssertEqual(rt.vmState, .starting)
        XCTAssertFalse(startContinued)
        try await waitUntil { await worker.provisionCancelled }
        XCTAssertFalse(startContinued, "account VM must not start while provisioning VM is still releasing")

        // Provisioning VM confirms stop & release -> account start proceeds automatically.
        await worker.releaseCancel()
        try await waitUntil { startContinued }
        XCTAssertEqual(phaseAtContinue, .waitingForIdle)
        XCTAssertEqual(model.store.baseInfo?.diskID, oldDiskID)
        XCTAssertEqual(model.baseSetup.backgroundPhase, .waitingForIdle)

        // Once the account is stopped again, idle provisioning resumes using cached downloads (no re-download).
        await worker.clearSuspension()
        rt.teardown(error: nil)
        try await waitUntil { model.store.baseInfo?.diskID == newDiskID }
        let downloads = await worker.downloadCalls
        let provisions = await worker.provisionCalls
        XCTAssertEqual(downloads, 1, "resuming after yield must reuse verified downloads")
        XCTAssertEqual(provisions, 2)
    }

    func testAccountStartAllowedDuringVerifyAndCommitWithoutCancelling() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendStage: .verifying)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
        defer { dispose(model, rt, root) }

        // First hold idle until rt stops, then let provisioning reach .verifying (VM released).
        boot(rt)
        model.prepareRuntimeOnFirstWindow()
        try await waitUntil { model.baseSetup.backgroundPhase == .waitingForIdle }
        let provisionCountWhileBusy = await worker.provisionCalls
        XCTAssertEqual(provisionCountWhileBusy, 0)

        rt.teardown(error: nil)
        try await waitUntil { await worker.provisionCalls == 1 && !model.baseSetup.needsYieldForAccountStart }
        XCTAssertEqual(model.baseSetup.backgroundPhase, .provisioning)

        // Provisioning VM is already released: starting an account does NOT preempt or cancel commit.
        boot(rt)
        XCTAssertEqual(rt.vmState, .running)
        await worker.releaseProvision()
        try await waitUntil { model.baseSetup.backgroundPhase == .idle && !model.baseSetup.hasActiveWork }

        XCTAssertEqual(model.store.baseInfo?.diskID, newDiskID)
        XCTAssertEqual(model.baseInfo?.diskID, newDiskID)
        XCTAssertFalse(model.baseUpdateAvailable)
        XCTAssertEqual(rt.vmState, .running, "committing new base must not interrupt running account")
        XCTAssertEqual(rt.config.baseDiskID, oldDiskID)

        // Newly created account after commit clones the new template.
        let freshID = try XCTUnwrap(AccountID("after-commit"))
        let fresh = try model.store.create(id: freshID, displayName: "提交后新建",
                                           network: .offline, node: nil, secret: nil, probe: nil)
        XCTAssertEqual(fresh.baseDiskID, newDiskID)
        let collectCalls = await worker.collectCalls
        XCTAssertEqual(collectCalls, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: model.store.paths.runDir.path)
            .allSatisfy { !$0.hasPrefix(BaseManifest.stagingPrefix) })
    }

    // MARK: - P1-2: Legacy base-paused self-healing, first-install pause, and discardResume protection

    func testBackgroundClearsLegacyBasePausedWithUsableBaseWhileFirstInstallStillHonorsPause() async throws {
        // Subcase A: Usable older base + legacy run/base-paused -> background startup self-heals
        // by deleting run/base-paused, clearing downloadPaused, completing the forward upgrade,
        // and unblocking subsequent account upgrade package preparation.
        do {
            let oldDiskID = String(repeating: "1", count: 64)
            let newDiskID = String(repeating: "2", count: 64)
            let manifest = try makeManifest(diskID: newDiskID, version: "13.20261221.1")
            let worker = ControlledBackgroundWorker(newDiskID: newDiskID)
            let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker,
                                                         prewritePaused: true, prewritePartial: true)
            defer { dispose(model, rt, root) }

            let pauseFile = model.store.paths.runDir.appendingPathComponent("base-paused")
            XCTAssertTrue(FileManager.default.fileExists(atPath: pauseFile.path))
            XCTAssertTrue(model.baseSetup.downloadPaused)
            XCTAssertTrue(model.baseSetup.hasPartial)

            model.prepareRuntimeOnFirstWindow()
            try await waitUntil {
                model.store.baseInfo?.diskID == newDiskID
                    && model.baseSetup.backgroundPhase == .idle
                    && !model.baseSetup.hasActiveWork
            }

            XCTAssertFalse(model.baseSetup.downloadPaused, "legacy base-paused must be cleared when auto-upgrading a usable base")
            XCTAssertFalse(FileManager.default.fileExists(atPath: pauseFile.path), "legacy run/base-paused marker must be removed")
            let downloadsAfterBase = await worker.downloadCalls
            let provisionsAfterBase = await worker.provisionCalls
            XCTAssertEqual(downloadsAfterBase, 1)
            XCTAssertEqual(provisionsAfterBase, 1)

            // Account upgrade package preparation is also unblocked once legacy base-paused is cleared.
            let plan = AccountUpgrade(manifest: try XCTUnwrap(rt.upgradeManifest()), paths: model.store.paths, id: rt.id)
            let ready = try await rt.prepareUpgradePackages(plan)
            XCTAssertTrue(ready)
            let downloadsAfterUpgrade = await worker.downloadCalls
            XCTAssertEqual(downloadsAfterUpgrade, 2)
        }

        // Subcase B: First-time install (!baseAvailable) + run/base-paused -> manual pause semantics stay intact.
        do {
            let newDiskID = String(repeating: "3", count: 64)
            let manifest = try makeManifest(diskID: newDiskID, version: "13.20261221.1")
            let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendDownload: true)
            _ = NSApplication.shared
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("base-first-paused-\(UUID().uuidString.prefix(8))")
            let paths = CCHPaths(root: root)
            let seed = AccountStore(paths: paths, secrets: MemorySecretStore())
            try seed.prepareDirectories()
            let pauseFile = paths.runDir.appendingPathComponent("base-paused")
            try FileOps.writeAtomically(Data("paused\n".utf8), to: pauseFile, mode: 0o600)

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
            XCTAssertFalse(model.baseAvailable)
            XCTAssertTrue(model.baseSetup.downloadPaused)
            XCTAssertTrue(FileManager.default.fileExists(atPath: pauseFile.path))

            model.prepareRuntimeOnFirstWindow()
            model.baseSetup.startBackgroundIfNeeded()
            try await Task.sleep(for: .milliseconds(50))

            let downloads = await worker.downloadCalls
            XCTAssertEqual(downloads, 0, "first-time install without a usable base must still respect base-paused")
            XCTAssertFalse(model.baseSetup.isWorking)
            XCTAssertEqual(model.baseSetup.backgroundPhase, .idle)
            XCTAssertTrue(model.baseSetup.downloadPaused)
            XCTAssertTrue(FileManager.default.fileExists(atPath: pauseFile.path), "first-time base-paused marker must remain on disk")
        }
    }

    func testAccountDownloadRespectsPauseAndProtectsPartialsUntilCancellation() async throws {
        let diskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: diskID, version: "13.20261221.1")
        for paused in [true, false] {
            let worker = ControlledBackgroundWorker(newDiskID: diskID, suspendDownload: true)
            let (model, rt, root) = try makeModelFixture(oldDiskID: diskID, manifest: manifest, worker: worker,
                                                         prewritePaused: paused, prewritePartial: true)
            defer { dispose(model, rt, root) }
            let plan = AccountUpgrade(manifest: try XCTUnwrap(rt.upgradeManifest()), paths: model.store.paths, id: rt.id)
            let request = Task { try await rt.prepareUpgradePackages(plan) }
            if paused {
                let ready = try await request.value
                XCTAssertFalse(ready)
                let calls = await worker.downloadCalls
                XCTAssertEqual(calls, 0)
            } else {
                try await waitUntil { await worker.downloadCalls == 1 }
                XCTAssertTrue(model.baseSetup.hasActiveWork)
                model.baseSetup.discardResume()
                XCTAssertTrue(model.baseSetup.hasPartial)
                request.cancel()
                do {
                    _ = try await request.value
                    XCTFail("Cancellation was ignored")
                } catch is CancellationError {}
            }
            XCTAssertFalse(model.baseSetup.hasActiveWork)
        }
    }

    func testBrowserMissCoalescesWithoutHoldingStartAndDrainsOnQuit() async throws {
        let diskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: diskID)
        let worker = ControlledBackgroundWorker(newDiskID: diskID, suspendDownload: true)
        let (store, cache, root) = try makeStoreFixture(oldDiskID: diskID)
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
            manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
        )) { _ in }
        let plan = AccountUpgrade(manifest: manifest, paths: store.paths, id: AccountID("browser")!)
        setup.cacheBrowserPackages(plan)
        setup.cacheBrowserPackages(plan)
        XCTAssertTrue(setup.hasActiveWork)
        XCTAssertFalse(setup.needsYieldForAccountStart)
        try await waitUntil { await worker.downloadCalls == 1 }
        setup.stop()
        await setup.waitUntilStopped()
        setup.cacheBrowserPackages(plan)
        XCTAssertFalse(setup.hasActiveWork)
        let calls = await worker.downloadCalls
        XCTAssertEqual(calls, 1)
    }

    func testPrepareUpgradePackagesUsesShortForegroundBackoffByDefaultAndPreservesCustomDelays() async throws {
        let diskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: diskID)

        // Default BaseSetup (using defaultBackgroundRetryDelays) passes short foreground backoff [.seconds(2), .seconds(5)].
        do {
            let worker = ControlledBackgroundWorker(newDiskID: diskID, transientDownloadFailures: 1)
            let (store, cache, root) = try makeStoreFixture(oldDiskID: diskID)
            defer { try? FileManager.default.removeItem(at: root) }

            let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
            )) { _ in }
            XCTAssertEqual(setup.upgradePackageRetryDelays, [.seconds(2), .seconds(5)])

            let id = try XCTUnwrap(AccountID("short-backoff"))
            let plan = AccountUpgrade(manifest: manifest, paths: store.paths, id: id)
            let started = ContinuousClock.now
            let ready = try await setup.prepareUpgradePackages(plan)
            let elapsed = ContinuousClock.now - started

            XCTAssertTrue(ready)
            let calls = await worker.downloadCalls
            XCTAssertEqual(calls, 2, "one transient failure should recover on the first 2s retry")
            XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(1800))
            XCTAssertLessThan(elapsed, .seconds(10), "must use 2s foreground backoff instead of 15s background backoff")
        }

        // Explicitly injected retryDelays (e.g. [.zero] or []) are preserved for tests.
        do {
            let (store, cache, root) = try makeStoreFixture(oldDiskID: diskID)
            defer { try? FileManager.default.removeItem(at: root) }
            let id = try XCTUnwrap(AccountID("custom-backoff"))
            let plan = AccountUpgrade(manifest: manifest, paths: store.paths, id: id)

            let zeroWorker = ControlledBackgroundWorker(newDiskID: diskID, transientDownloadFailures: 1)
            let zeroSetup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                manifest: manifest, indexSize: 1, downloader: zeroWorker, provisioner: zeroWorker, guestBin: zeroWorker
            ), retryDelays: [.zero]) { _ in }
            XCTAssertEqual(zeroSetup.upgradePackageRetryDelays, [.zero])
            let ready = try await zeroSetup.prepareUpgradePackages(plan)
            XCTAssertTrue(ready)
            let zeroCalls = await zeroWorker.downloadCalls
            XCTAssertEqual(zeroCalls, 2)

            let emptyWorker = ControlledBackgroundWorker(newDiskID: diskID, transientDownloadFailures: 1)
            let emptySetup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                manifest: manifest, indexSize: 1, downloader: emptyWorker, provisioner: emptyWorker, guestBin: emptyWorker
            ), retryDelays: []) { _ in }
            XCTAssertEqual(emptySetup.upgradePackageRetryDelays, [])
            do {
                _ = try await emptySetup.prepareUpgradePackages(plan)
                XCTFail("expected transient error to fail immediately when retryDelays is empty")
            } catch {}
            let emptyCalls = await emptyWorker.downloadCalls
            XCTAssertEqual(emptyCalls, 1)
        }
    }

    func testDiscardResumeRefusedDuringBackgroundDownloadAndDisablesViewAction() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendDownload: true)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker,
                                                     prewritePartial: true)
        defer { dispose(model, rt, root) }

        let partFile = model.store.paths.downloadsPartDir.appendingPathComponent(String(repeating: "a", count: 64) + ".part")
        XCTAssertTrue(FileManager.default.fileExists(atPath: partFile.path))

        model.prepareRuntimeOnFirstWindow()
        try await waitUntil { await worker.downloadCalls == 1 }
        XCTAssertTrue(model.baseSetup.hasActiveWork)

        // Calling discardResume while background download is active must be a no-op.
        model.baseSetup.discardResume()
        XCTAssertTrue(FileManager.default.fileExists(atPath: partFile.path), "active background download must protect .part file")
        XCTAssertTrue(model.baseSetup.hasPartial)

        // BaseSetupView.Facts mirrors hasActiveWork so UI disables discard button.
        let activeFacts = BaseSetupView.Facts(hasPartial: true, hasActiveWork: model.baseSetup.hasActiveWork)
        XCTAssertTrue(activeFacts.hasActiveWork)

        model.baseSetup.stop()
        await model.baseSetup.waitUntilStopped()
        XCTAssertFalse(model.baseSetup.hasActiveWork)

        // Once stopped, discardResume works normally.
        model.baseSetup.discardResume()
        XCTAssertFalse(FileManager.default.fileExists(atPath: partFile.path))
    }

    // MARK: - #480 unstopped provisioning VM

    private func stagingDirectories(_ paths: CCHPaths) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: paths.runDir, includingPropertiesForKeys: nil)) ?? [])
            .filter(paths.isBaseStagingDirectory)
    }

    func testUnstoppedProvisioningVMBlocksStartsAndReprovisionWithoutATaskThenResumes() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let machine = UnstoppedProvisioningMachine()
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, unstoppedOnce: machine)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
        defer {
            machine.stopped = true
            MediaOccupancy.shared.refresh()
            dispose(model, rt, root)
        }
        let paths = model.store.paths

        model.prepareRuntimeOnFirstWindow()
        try await waitUntil(timeout: .seconds(10)) {
            await worker.provisionCalls == 1 && !model.baseSetup.hasActiveWork
        }
        // No finished task stands in for the lock, yet the staging media is kept and claimed.
        XCTAssertFalse(model.baseSetup.hasActiveWork)
        XCTAssertTrue(model.baseSetup.provisioningMediaOccupied)
        XCTAssertEqual(stagingDirectories(paths).count, 1, "staging must survive while its VM may write it")
        XCTAssertTrue(model.baseSetup.needsYieldForAccountStart)

        // Account admission: the start is refused once, never booted next to the unstopped VM.
        var results: [String] = []
        rt.onStartVMForTesting = { _, _, _ in XCTFail("account VM booted beside an unstopped provisioning VM"); return true }
        rt.start { if case .failure(let error) = $0 { results.append(String(describing: error)) } }
        try await waitUntil { !results.isEmpty }
        XCTAssertEqual(results, [AccountRuntime.provisioningVMUnstopped])
        XCTAssertEqual(rt.vmState, .stopped)

        // Retry and foreground setup cannot re-provision over the claimed media.
        model.baseSetup.retryBackgroundUpdate()
        try await waitUntil { model.baseSetup.backgroundPhase == .waitingForIdle && !model.baseSetup.hasActiveWork }
        model.baseSetup.start()
        XCTAssertEqual(model.baseSetup.state, .failed(BaseSetup.unstoppedMessage, detail: nil))
        XCTAssertFalse(model.baseSetup.hasActiveWork)
        let calls = await worker.provisionCalls
        XCTAssertEqual(calls, 1)

        // Once VZ confirms the stop, the orphaned staging goes and preparation resumes.
        rt.onStartVMForTesting = nil
        machine.stopped = true
        MediaOccupancy.shared.refresh()
        XCTAssertFalse(model.baseSetup.provisioningMediaOccupied)
        try await waitUntil(timeout: .seconds(10)) { model.store.baseInfo?.diskID == newDiskID }
        let resumed = await worker.provisionCalls
        XCTAssertEqual(resumed, 2)
        XCTAssertFalse(model.baseSetup.needsYieldForAccountStart)
    }

    func testForegroundTakeoverRefusesWhenDrainedBackgroundVMGoesUnstopped() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let machine = UnstoppedProvisioningMachine()
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendStage: .installingPackages,
                                                unstoppedOnCancel: machine)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
        defer {
            machine.stopped = true
            MediaOccupancy.shared.refresh()
            dispose(model, rt, root)
        }

        model.prepareRuntimeOnFirstWindow()
        try await waitUntil { await worker.provisionCalls == 1 }
        XCTAssertFalse(model.baseSetup.provisioningMediaOccupied, "free when the takeover starts")

        // The claim appears only while the foreground drains the cancelled background VM.
        model.baseSetup.start()
        try await waitUntil(timeout: .seconds(10)) { !model.baseSetup.hasActiveWork }
        XCTAssertTrue(model.baseSetup.provisioningMediaOccupied)
        let calls = await worker.provisionCalls
        XCTAssertEqual(calls, 1, "no second provisioning VM beside the unstopped one")
        XCTAssertEqual(model.baseSetup.state, .failed(BaseSetup.unstoppedMessage, detail: nil))
        XCTAssertEqual(model.store.baseInfo?.diskID, oldDiskID)
    }

    func testQuitWithUnstoppedProvisioningVMIsBounded() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let machine = UnstoppedProvisioningMachine()
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, unstoppedOnce: machine)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
        defer {
            machine.stopped = true
            MediaOccupancy.shared.refresh()
            dispose(model, rt, root)
        }

        model.prepareRuntimeOnFirstWindow()
        try await waitUntil(timeout: .seconds(10)) {
            await worker.provisionCalls == 1 && !model.baseSetup.hasActiveWork
        }
        XCTAssertTrue(model.baseSetup.provisioningMediaOccupied)

        let quit = expectation(description: "quit completes while the provisioning VM is unstopped")
        let started = ContinuousClock.now
        model.stopAll { quit.fulfill() }
        await fulfillment(of: [quit], timeout: 3)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
        XCTAssertTrue(model.baseSetup.provisioningMediaOccupied, "quit keeps the claim until process exit")
        XCTAssertEqual(stagingDirectories(model.store.paths).count, 1)
    }

    // MARK: - Second-round P1 & P2 regression tests

    func testYieldWhenBaseBecomesUnreadableExitsProvisioningAndStartsOnce() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendStage: .installingPackages,
                                                delayCancelRelease: true)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
        defer { dispose(model, rt, root) }

        model.prepareRuntimeOnFirstWindow()
        try await waitUntil { await worker.provisionCalls == 1 }
        XCTAssertTrue(model.baseSetup.needsYieldForAccountStart)

        var yieldCount = 0
        let originalYield = rt.yieldBeforeStartVM
        rt.yieldBeforeStartVM = {
            yieldCount += 1
            return await originalYield()
        }

        var startFinished = false
        rt.start { _ in startFinished = true }
        try await waitUntil { await worker.provisionCancelled }

        // Remove base directory while provisioning is releasing so store.baseInfo becomes nil.
        try FileManager.default.removeItem(at: model.store.paths.baseDir)
        await worker.releaseCancel()
        try await waitUntil { startFinished }

        XCTAssertEqual(yieldCount, 1, "single start must yield at most once even if base becomes unreadable")
        XCTAssertEqual(model.baseSetup.backgroundPhase, .idle)
        XCTAssertFalse(model.baseSetup.needsYieldForAccountStart)
        XCTAssertFalse(model.baseSetup.hasActiveWork)
    }

    func testManualUpdateTakeoverArbitratesAccountStartDuringDrainAndProvisioning() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)

        // Subcase A: manual updateBase() takes over while background VM is still releasing (draining).
        do {
            let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendStage: .installingPackages,
                                                    delayCancelRelease: true)
            let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
            defer { dispose(model, rt, root) }

            model.prepareRuntimeOnFirstWindow()
            try await waitUntil { await worker.provisionCalls == 1 }

            // User triggers manual foreground setup while background VM is running -> foreground drains old background VM.
            model.startRuntimePreparation()
            XCTAssertTrue(model.baseSetup.isWorking)
            XCTAssertTrue(rt.needsYieldBeforeStartVM(), "draining old background VM must still arbitrate account start")

            var startContinued = false
            rt.start { _ in startContinued = true }
            XCTAssertFalse(startContinued)
            await worker.releaseCancel()
            try await waitUntil { startContinued }
            XCTAssertFalse(model.baseSetup.isWorking)
        }

        // Subcase B: foreground preparation is in provisioning -> account start preempts & waits.
        do {
            let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendStage: .installingPackages,
                                                    delayCancelRelease: true)
            let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
            defer { dispose(model, rt, root) }

            model.startRuntimePreparation()
            try await waitUntil { await worker.provisionCalls == 1 }
            XCTAssertTrue(model.baseSetup.isWorking)
            XCTAssertTrue(rt.needsYieldBeforeStartVM(), "foreground manual provisioning must arbitrate account start")

            var startContinued = false
            rt.start { _ in startContinued = true }
            XCTAssertEqual(rt.vmState, .starting)
            XCTAssertFalse(startContinued)
            try await waitUntil { await worker.provisionCancelled }
            XCTAssertFalse(startContinued)

            await worker.releaseCancel()
            try await waitUntil { startContinued }
            XCTAssertFalse(model.baseSetup.isWorking)
            XCTAssertEqual(model.store.baseInfo?.diskID, oldDiskID)
        }

        // Subcase C: foreground preparation is only downloading -> account start is NOT blocked or yielded.
        do {
            let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendDownload: true)
            let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
            defer { dispose(model, rt, root) }

            model.startRuntimePreparation()
            try await waitUntil { await worker.downloadCalls == 1 }
            XCTAssertTrue(model.baseSetup.isWorking)
            XCTAssertFalse(rt.preparationBlocksStart())
            XCTAssertFalse(rt.needsYieldBeforeStartVM(), "foreground download with usable old base must not block account start")
            model.baseSetup.stop()
            await model.baseSetup.waitUntilStopped()
        }
    }

    func testFirstWindowAutoSetupDoesNotDowngradeNewerBaseOrUnknownSameVersionWhenInstallingClaude() async throws {
        // Subcase A: 0 accounts, missing Claude Code, installed base is NEWER (13.20261212.1 > 13.20261211.1).
        do {
            let newerDiskID = String(repeating: "9", count: 64)
            let bundledDiskID = String(repeating: "2", count: 64)
            let claudeMedia = Data("fixture-claude".utf8)
            let manifest = try makeManifest(diskID: bundledDiskID, version: "13.20261211.1",
                                            claudeRawData: claudeMedia)
            let worker = ControlledBackgroundWorker(newDiskID: bundledDiskID, claudeMedia: claudeMedia)
            _ = NSApplication.shared
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("base-auto-newer-\(UUID().uuidString.prefix(8))")
            let paths = CCHPaths(root: root)
            let seed = AccountStore(paths: paths, secrets: MemorySecretStore())
            try seed.prepareDirectories()
            try commitFixtureBase(in: seed, diskID: newerDiskID, version: "13.20261212.1")
            let model = try AppModel(
                paths: paths, secrets: MemorySecretStore(),
                baseSetupInputs: .init(manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker)
            )
            defer {
                model.baseSetup.stop()
                model.shutdownControl()
                try? FileManager.default.removeItem(at: root)
            }

            XCTAssertTrue(model.showsSetupPage)
            model.prepareRuntimeOnFirstWindow()
            await model.baseSetup.waitUntilStopped()

            let sysDownloads = await worker.downloadCalls
            let provisions = await worker.provisionCalls
            XCTAssertEqual(sysDownloads, 0, "first-window auto Claude install must not download older base")
            XCTAssertEqual(provisions, 0, "first-window auto Claude install must not provision older base")
            XCTAssertEqual(model.store.baseInfo?.diskID, newerDiskID)
            XCTAssertEqual(model.claudeCache.installedVersion, manifest.claudeCode.version)
        }

        // Subcase B: 0 accounts, missing Claude Code, installed base has same version with unknown diskID.
        do {
            let unknownDiskID = String(repeating: "7", count: 64)
            let bundledDiskID = String(repeating: "2", count: 64)
            let claudeMedia = Data("fixture-claude".utf8)
            let manifest = try makeManifest(diskID: bundledDiskID, version: "13.20261211.1",
                                            overrideSupersedes: .some([String(repeating: "1", count: 64)]),
                                            claudeRawData: claudeMedia)
            let worker = ControlledBackgroundWorker(newDiskID: bundledDiskID, claudeMedia: claudeMedia)
            _ = NSApplication.shared
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("base-auto-unknown-\(UUID().uuidString.prefix(8))")
            let paths = CCHPaths(root: root)
            let seed = AccountStore(paths: paths, secrets: MemorySecretStore())
            try seed.prepareDirectories()
            try commitFixtureBase(in: seed, diskID: unknownDiskID, version: "13.20261211.1")
            let model = try AppModel(
                paths: paths, secrets: MemorySecretStore(),
                baseSetupInputs: .init(manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker)
            )
            defer {
                model.baseSetup.stop()
                model.shutdownControl()
                try? FileManager.default.removeItem(at: root)
            }

            model.prepareRuntimeOnFirstWindow()
            await model.baseSetup.waitUntilStopped()

            let sysDownloads = await worker.downloadCalls
            let provisions = await worker.provisionCalls
            XCTAssertEqual(sysDownloads, 0, "first-window auto Claude install must not replace unknown same-version base")
            XCTAssertEqual(provisions, 0)
            XCTAssertEqual(model.store.baseInfo?.diskID, unknownDiskID)
        }
    }

    func testCancelPendingStartClearsBootTextAndReChecksIdleAfterRelease() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendStage: .installingPackages,
                                                delayCancelRelease: true)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
        defer { dispose(model, rt, root) }

        model.prepareRuntimeOnFirstWindow()
        try await waitUntil { await worker.provisionCalls == 1 }

        var failures = 0
        rt.start { if case .failure = $0 { failures += 1 } }
        rt.start { if case .failure = $0 { failures += 1 } }
        XCTAssertEqual(rt.vmState, .starting)
        XCTAssertNotNil(rt.bootText)
        try await waitUntil { await worker.provisionCancelled }

        // User stops the account while provisioning VM is still releasing.
        rt.stop()
        XCTAssertEqual(failures, 2)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertNil(rt.bootText, "cancelling pending start must clear stale bootText")

        // Release old provisioning task -> BaseSetup proactively re-checks idle and resumes provisioning!
        await worker.clearSuspension()
        await worker.releaseCancel()
        try await waitUntil { model.store.baseInfo?.diskID == newDiskID }
        let downloads = await worker.downloadCalls
        let provisions = await worker.provisionCalls
        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(provisions, 2)
    }

    func testBusyYieldDuringExtractionPreservesComponentsAndResumesWhenIdle() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, throwBusyYieldOnce: true)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
        defer { dispose(model, rt, root) }

        // Hold a plugin edit permit so canProvisionBaseInBackground is false when busy yield completes.
        let editPermit = try XCTUnwrap(rt.beginPluginEdit("fixture"))
        model.prepareRuntimeOnFirstWindow()
        try await waitUntil { model.baseSetup.backgroundPhase == .waitingForIdle }
        // Now release permit -> background provisioning starts, hits ResourceBusyYield once (e.g. concurrent edit),
        // preserves components, and proactively re-checks idle to complete commit!
        rt.finishPluginEdit(editPermit)
        try await waitUntil { model.store.baseInfo?.diskID == newDiskID }

        let downloads = await worker.downloadCalls
        let provisions = await worker.provisionCalls
        XCTAssertEqual(downloads, 1, "busy yield must preserve verified components without re-downloading")
        XCTAssertEqual(provisions, 2)
    }

    func testBundledRealManifestUpgradesKnownSameVersionPredecessorAndRejectsDowngradeEvenIfListed() throws {
        // Load the real bundled app/Resources/runtime-manifest.json unmodified.
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
        let realManifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: file))
        try realManifest.validate()

        let predecessorID = "f1b81ff37878789b1f55de70f5d52b1cb47fa9414c7e185ff1af23aa129b10c4"
        let hash = String(repeating: "a", count: 64)
        let sameVersionPredecessor = BaseManifest(version: realManifest.manifestVersion, diskID: predecessorID,
                                                  diskSHA256: hash, diskSize: 1, efiSHA256: hash)
        XCTAssertTrue(RuntimeFreshness.canAutoUpgrade(installed: sameVersionPredecessor, to: realManifest),
                      "real bundled manifest must auto-upgrade known same-version predecessor")

        // Even if a manifest mistakenly lists a newer version's diskID in supersedes_disk_ids,
        // explicit version downgrade must still be rejected.
        let newerInstalled = BaseManifest(version: "13.20261299.1", diskID: predecessorID,
                                          diskSHA256: hash, diskSize: 1, efiSHA256: hash)
        XCTAssertFalse(RuntimeFreshness.canAutoUpgrade(installed: newerInstalled, to: realManifest),
                       "supersedes_disk_ids must only apply to same-version revisions, never override a downgrade")
    }

    // MARK: - P1-3: Forward-only automatic upgrade direction

    func testAutoUpgradeDirectionSameVersionForward() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID, version: "13.20261211.1", overrideSupersedes: .some([oldDiskID]))
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID)
        let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID, oldVersion: "13.20261211.1")
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertTrue(RuntimeFreshness.canAutoUpgrade(installed: store.baseInfo, to: manifest))
        let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
            manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
        )) { _ in }
        setup.startBackgroundIfNeeded()
        await setup.waitUntilStopped()
        XCTAssertEqual(store.baseInfo?.diskID, newDiskID)
    }

    func testAutoUpgradeDirectionDowngradeRejected() async throws {
        let newerDiskID = String(repeating: "9", count: 64)
        let olderDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: olderDiskID, version: "13.20261211.1", overrideSupersedes: .some(nil))
        let worker = ControlledBackgroundWorker(newDiskID: olderDiskID)
        let (store, cache, root) = try makeStoreFixture(oldDiskID: newerDiskID, oldVersion: "13.20261212.1")
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertFalse(RuntimeFreshness.canAutoUpgrade(installed: store.baseInfo, to: manifest))
        let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
            manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
        )) { _ in }
        setup.startBackgroundIfNeeded()
        await setup.waitUntilStopped()

        let downloads = await worker.downloadCalls
        XCTAssertEqual(downloads, 0, "older bundled manifest must not auto-downgrade a newer base")
        XCTAssertEqual(store.baseInfo?.diskID, newerDiskID)
    }

    func testAutoUpgradeDirectionUnknownSourceRejectedButManualAllowed() async throws {
        let unknownDiskID = String(repeating: "7", count: 64)
        let targetDiskID = String(repeating: "2", count: 64)
        // Same version, unknownDiskID is NOT listed in supersedes_disk_ids.
        let manifest = try makeManifest(diskID: targetDiskID, version: "13.20261211.1",
                                        overrideSupersedes: .some([String(repeating: "1", count: 64)]))
        let worker = ControlledBackgroundWorker(newDiskID: targetDiskID)
        let (store, cache, root) = try makeStoreFixture(oldDiskID: unknownDiskID, oldVersion: "13.20261211.1")
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertFalse(RuntimeFreshness.canAutoUpgrade(installed: store.baseInfo, to: manifest))
        let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
            manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
        )) { _ in }
        setup.startBackgroundIfNeeded()
        await setup.waitUntilStopped()
        let autoDownloads = await worker.downloadCalls
        XCTAssertEqual(autoDownloads, 0, "unknown same-version diskID must not auto-replace")
        XCTAssertEqual(store.baseInfo?.diskID, unknownDiskID)

        // Manual foreground start() still works.
        setup.start()
        await setup.waitUntilStopped()
        XCTAssertEqual(store.baseInfo?.diskID, targetDiskID)
    }

    // MARK: - P1-4: Failure classification (real HTTP bad checksum, local provision failure, transient backoff)

    func testRealHTTPAllSourcesChecksumMismatchStopsAfterOnePassWithoutRetry() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID)
        defer { try? FileManager.default.removeItem(at: root) }

        // Local HTTP origin that always serves wrong bytes of the expected length.
        let expectedImage = Data("expected-valid-debian-image-bytes".utf8)
        let corruptBody = Data("CORRUPT!-valid-debian-image-bytes".utf8)
        XCTAssertEqual(expectedImage.count, corruptBody.count)
        let origin = try BadChecksumHTTPOrigin(body: corruptBody)
        defer { origin.stop() }

        let resources = root.appendingPathComponent("resources")
        try FileManager.default.createDirectory(at: resources.appendingPathComponent("guest"), withIntermediateDirectories: true)
        let indexData = Data("bundled-index".utf8)
        try indexData.write(to: resources.appendingPathComponent("guest/Packages.gz"))
        let debData = Data("deb-pkg".utf8)
        let debHash = sha256Hex(debData)
        // Pre-populate the verified deb cache so the assertion isolates the two image mirrors.
        try FileManager.default.createDirectory(at: store.paths.downloadsSHA256Dir, withIntermediateDirectories: true)
        try FileOps.writeAtomically(debData, to: store.paths.downloadsSHA256Dir.appendingPathComponent(debHash), mode: 0o600)
        let claudeData = Data("claude-bin".utf8)
        let newDiskID = String(repeating: "2", count: 64)
        let manifestJSON: [String: Any] = [
            "schema_version": 1,
            "manifest_version": "13.20261211.1",
            "disk_id": newDiskID,
            "required_free_bytes": 1,
            "mirrors": [
                "debian_cloud": [
                    ["base_url": "https://mirror1.test/cloud", "allowed_hosts": ["mirror1.test"]],
                    ["base_url": "https://mirror2.test/cloud", "allowed_hosts": ["mirror2.test"]],
                ],
                "debian_main": [["base_url": "https://mirror1.test/debian", "allowed_hosts": ["mirror1.test"]]],
                "debian_security": [["base_url": "https://mirror1.test/sec", "allowed_hosts": ["mirror1.test"]]],
                "snapshot": [
                    "base_url": "https://snapshot.debian.org/archive",
                    "allowed_hosts": ["snapshot.debian.org"],
                    "timestamp": "20261203T000000Z",
                    "max_concurrency": 1,
                ],
            ],
            "debian_image": [
                "build": "20261203-1",
                "relative_path": "disk.tar.xz",
                "size_bytes": expectedImage.count,
                "sha256": sha256Hex(expectedImage),
            ],
            "packages_index": [
                "resource": "guest/Packages.gz",
                "sha256": sha256Hex(indexData),
            ],
            "deb_packages": [[
                "name": "demo", "version": "1", "arch": "arm64", "archive": "debian_main",
                "pool_path": "pool/main/demo.deb", "filename": "demo_1_arm64.deb",
                "size_bytes": debData.count, "sha256": sha256Hex(debData),
            ]],
            "claude_code": [
                "version": "2.1.334",
                "zst_url": "https://claude.test/claude.zst",
                "zst_size_bytes": claudeData.count,
                "zst_sha256": sha256Hex(claudeData),
                "raw_url": "https://claude.test/claude",
                "raw_size_bytes": claudeData.count,
                "raw_sha256": sha256Hex(claudeData),
                "allowed_hosts": ["claude.test"],
            ],
        ]
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: JSONSerialization.data(withJSONObject: manifestJSON))
        let downloader = ComponentDownloader(paths: store.paths, resources: resources, loopbackOriginForTesting: origin.url)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID)
        let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
            manifest: manifest, indexSize: UInt64(indexData.count),
            downloader: downloader, provisioner: worker, guestBin: worker
        ), retryDelays: [.milliseconds(10), .milliseconds(10), .milliseconds(10)]) { _ in }

        setup.startBackgroundIfNeeded()
        await setup.waitUntilStopped()

        if case .failed = setup.backgroundPhase {} else {
            XCTFail("expected failed phase after all-source checksum mismatch, got \(setup.backgroundPhase)")
        }
        let imageRequests = origin.paths.filter { $0.hasSuffix("/disk.tar.xz") }
        XCTAssertEqual(imageRequests.count, 2, "must try each mirror once without 5x backoff re-downloading corrupt mirrors")
        XCTAssertEqual(store.baseInfo?.diskID, oldDiskID)

        // Host network recovery must NOT restart a non-transient checksum failure.
        setup.notifyNetworkRestored()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(origin.paths.filter { $0.hasSuffix("/disk.tar.xz") }.count, 2)
    }

    func testNetworkRestoredDoesNotRestartFailedLocalProvisioning() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, corruptProvision: true)
        let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID)
        defer { try? FileManager.default.removeItem(at: root) }

        let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
            manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
        ), retryDelays: [.milliseconds(10)]) { _ in }
        setup.startBackgroundIfNeeded()
        await setup.waitUntilStopped()

        if case .failed = setup.backgroundPhase {} else {
            XCTFail("expected failed phase, got \(setup.backgroundPhase)")
        }
        let downloadsBefore = await worker.downloadCalls
        let provisionsBefore = await worker.provisionCalls
        XCTAssertEqual(downloadsBefore, 1)
        XCTAssertEqual(provisionsBefore, 1)

        // Network recovery must NOT restart failed local provisioning.
        setup.notifyNetworkRestored()
        try await Task.sleep(for: .milliseconds(50))
        let downloadsAfter = await worker.downloadCalls
        let provisionsAfter = await worker.provisionCalls
        XCTAssertEqual(downloadsAfter, 1)
        XCTAssertEqual(provisionsAfter, 1)
        XCTAssertEqual(store.baseInfo?.diskID, oldDiskID)
    }

    func testBackgroundCorruptDownloadAndProvisionPreserveOldBase() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)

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
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendStage: .installingPackages)
        let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID)
        defer { try? FileManager.default.removeItem(at: root) }
        let beforeDisk = try Data(contentsOf: store.paths.baseDir.appendingPathComponent(BaseManifest.diskName))

        let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
            manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
        )) { _ in }
        setup.startBackgroundIfNeeded()
        try await waitUntil { await worker.provisionCalls == 1 }
        XCTAssertEqual(setup.backgroundPhase, .provisioning)

        setup.stop()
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
        try await waitUntil { setup.backgroundPhase == .retryScheduled(attempt: 2) }
        let attemptsBeforeRecovery = await worker.downloadCalls
        XCTAssertEqual(attemptsBeforeRecovery, 2)
        XCTAssertEqual(store.baseInfo?.diskID, oldDiskID)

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

    func testBackgroundInsufficientDiskSpaceResumesAfterSpaceRecoversOnResourceChange() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)

        // Subcase A: Paused during background download -> stays paused while still short -> resumes download once space recovers.
        do {
            let meter = DiskSpaceMeter(1_000_000_000)
            let worker = ControlledBackgroundWorker(
                newDiskID: newDiskID,
                downloadError: ComponentDownloader.Failure.insufficientDiskSpace(
                    required: manifest.requiredFreeBytes, available: 1_000_000_000
                )
            )
            let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID)
            defer { try? FileManager.default.removeItem(at: root) }

            let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker,
                freeBytes: { _ in meter.available }
            ), retryDelays: [.milliseconds(10)]) { _ in }

            setup.startBackgroundIfNeeded()
            await setup.waitUntilStopped()
            XCTAssertEqual(setup.backgroundPhase, .pausedInsufficientDiskSpace(
                required: manifest.requiredFreeBytes, available: 1_000_000_000
            ))
            let downloadsPaused = await worker.downloadCalls
            XCTAssertEqual(downloadsPaused, 1)

            // Resource change while disk space is still below threshold must stay paused.
            setup.notifyResourceAvailabilityChanged()
            try await Task.sleep(for: .milliseconds(30))
            let downloadsStillShort = await worker.downloadCalls
            XCTAssertEqual(downloadsStillShort, 1)
            XCTAssertEqual(setup.backgroundPhase, .pausedInsufficientDiskSpace(
                required: manifest.requiredFreeBytes, available: 1_000_000_000
            ))

            // Disk space recovers -> notifyResourceAvailabilityChanged re-enters download & completes commit.
            meter.set(manifest.requiredFreeBytes + 1_000_000_000)
            await worker.setDownloadError(nil)
            setup.notifyResourceAvailabilityChanged()
            await setup.waitUntilStopped()

            XCTAssertEqual(setup.backgroundPhase, .idle)
            XCTAssertEqual(store.baseInfo?.diskID, newDiskID)
            let downloadsAfterRecovery = await worker.downloadCalls
            let provisionsAfterRecovery = await worker.provisionCalls
            XCTAssertEqual(downloadsAfterRecovery, 2)
            XCTAssertEqual(provisionsAfterRecovery, 1)
        }

        // Subcase B: Paused during background provisioning -> stays paused while still short -> resumes provisioning without re-downloading.
        do {
            let meter = DiskSpaceMeter(1_000_000_000)
            let worker = ControlledBackgroundWorker(newDiskID: newDiskID)
            let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID)
            defer { try? FileManager.default.removeItem(at: root) }

            let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker,
                freeBytes: { _ in meter.available }
            )) { _ in }

            setup.startBackgroundIfNeeded()
            await setup.waitUntilStopped()
            XCTAssertEqual(setup.backgroundPhase, .pausedInsufficientDiskSpace(
                required: manifest.requiredFreeBytes, available: 1_000_000_000
            ))
            let downloadsPaused = await worker.downloadCalls
            let provisionsPaused = await worker.provisionCalls
            XCTAssertEqual(downloadsPaused, 1)
            XCTAssertEqual(provisionsPaused, 0)

            // Resource change while space is still insufficient keeps provisioning paused.
            setup.notifyResourceAvailabilityChanged()
            try await Task.sleep(for: .milliseconds(30))
            let provisionsStillShort = await worker.provisionCalls
            XCTAssertEqual(provisionsStillShort, 0)

            // Disk space recovers -> notifyResourceAvailabilityChanged resumes provisioning using cached components.
            meter.set(manifest.requiredFreeBytes + 1_000_000_000)
            setup.notifyResourceAvailabilityChanged()
            await setup.waitUntilStopped()

            XCTAssertEqual(setup.backgroundPhase, .idle)
            XCTAssertEqual(store.baseInfo?.diskID, newDiskID)
            let downloadsAfterRecovery = await worker.downloadCalls
            let provisionsAfterRecovery = await worker.provisionCalls
            XCTAssertEqual(downloadsAfterRecovery, 1, "resuming provisioning after disk recovery must reuse verified downloads")
            XCTAssertEqual(provisionsAfterRecovery, 1)
        }
    }

    // MARK: - P2-7: Quit gate blocks late first-window callback and stop() seals admission

    func testStopAllBlocksLateFirstWindowCallbackAndCompletesOnce() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID)
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, manifest: manifest, worker: worker)
        defer { dispose(model, rt, root) }

        var stopCompletions = 0
        model.stopAll { stopCompletions += 1 }
        try await waitUntil { stopCompletions == 1 }

        // Simulate late AppDelegate first-window callback arriving after stopAll.
        model.prepareRuntimeOnFirstWindow()
        model.baseSetup.startBackgroundIfNeeded()
        model.baseSetup.notifyNetworkRestored()
        try await Task.sleep(for: .milliseconds(40))

        let downloads = await worker.downloadCalls
        XCTAssertEqual(downloads, 0, "stopAll + stop() must seal automatic background admission")
        XCTAssertFalse(model.baseSetup.hasActiveWork)
        XCTAssertEqual(stopCompletions, 1)
    }

    // MARK: - P2-5: First clone tolerates concurrent base swap while still rejecting corruption

    func testFirstCloneRetriesOnceWhenBaseSwapsMidVerificationForCreateAndReset() throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("base-swap-clone-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)

        let seedStore = AccountStore(paths: paths, secrets: MemorySecretStore())
        try seedStore.prepareDirectories()
        try commitFixtureBase(in: seedStore, diskID: oldDiskID, payload: "old-gen-base")
        let resetID = try XCTUnwrap(AccountID("to-reset"))
        _ = try seedStore.create(id: resetID, displayName: "待重置",
                                 network: .offline, node: nil, secret: nil, probe: nil)

        // Case 1: Fresh store (verifiedLocalBase == nil) runs create; commitBaseStaging swaps mid-verify.
        let storeForCreate = AccountStore(paths: paths, secrets: MemorySecretStore())
        var swappedForCreate = false
        storeForCreate.diskCheckpoint = { [self] point in
            guard point == "base.beforeVerify", !swappedForCreate else { return }
            swappedForCreate = true
            try? commitFixtureBase(in: storeForCreate, diskID: newDiskID, payload: "new-gen-base-1")
        }
        let createdID = try XCTUnwrap(AccountID("created-during-swap"))
        let created = try storeForCreate.create(id: createdID, displayName: "换代中新建",
                                                network: .offline, node: nil, secret: nil, probe: nil)
        XCTAssertTrue(swappedForCreate)
        XCTAssertEqual(created.baseDiskID, newDiskID)

        // Case 2: Fresh store (verifiedLocalBase == nil) runs reset; commitBaseStaging swaps mid-verify.
        let thirdDiskID = String(repeating: "3", count: 64)
        let storeForReset = AccountStore(paths: paths, secrets: MemorySecretStore())
        var swappedForReset = false
        storeForReset.diskCheckpoint = { [self] point in
            guard point == "base.beforeVerify", !swappedForReset else { return }
            swappedForReset = true
            try? commitFixtureBase(in: storeForReset, diskID: thirdDiskID, payload: "new-gen-base-2")
        }
        let resetConfig = try storeForReset.reset(resetID)
        XCTAssertTrue(swappedForReset)
        XCTAssertEqual(resetConfig.baseDiskID, thirdDiskID)
    }

    func testFirstCloneStillRejectsCorruptedUnchangedBase() throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("base-corrupt-clone-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)

        let seedStore = AccountStore(paths: paths, secrets: MemorySecretStore())
        try seedStore.prepareDirectories()
        try commitFixtureBase(in: seedStore, diskID: oldDiskID, payload: "valid-base-bytes")

        // Corrupt base disk on disk without swapping manifest.
        try Data("CORRUPT-base-byt".utf8).write(to: paths.baseDir.appendingPathComponent(BaseManifest.diskName))

        let freshStore = AccountStore(paths: paths, secrets: MemorySecretStore())
        let id = try XCTUnwrap(AccountID("should-fail"))
        XCTAssertThrowsError(try freshStore.create(id: id, displayName: "损坏拒绝",
                                                   network: .offline, node: nil, secret: nil, probe: nil)) { error in
            if case ProvisioningError.invalidComponents = error {} else {
                XCTFail("expected invalidComponents, got \(error)")
            }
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

    // MARK: - Issue #385: Account upgrade vs background base provisioning mutual exclusion & idle resume

    func testAccountUpgradeYieldsBackgroundProvisioningAndResumesBaseAfterAccountStops() async throws {
        let oldDiskID = "21ca8e" + String(repeating: "0", count: 58)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID, version: "13.20261213.1")
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID, suspendStage: .installingPackages,
                                                delayCancelRelease: true)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, oldVersion: "13.20261204.1",
                                                     manifest: manifest, worker: worker)
        defer { dispose(model, rt, root) }

        // Start background base provisioning and pause it while provisioning VM is live.
        model.prepareRuntimeOnFirstWindow()
        try await waitUntil { await worker.provisionCalls == 1 }
        XCTAssertEqual(model.baseSetup.backgroundPhase, .provisioning)
        XCTAssertTrue(model.baseSetup.needsYieldForAccountStart)

        var upgradeStartedBeforeRelease = false
        var upgradeRuns = 0
        var ordinaryBoots = 0
        rt.runUpgradeForTesting = { _ in
            upgradeRuns += 1
            let released = await worker.cancelReleased
            if !released { upgradeStartedBeforeRelease = true }
            return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
        }
        rt.onStartVMForTesting = { plan, _, completion in
            ordinaryBoots += 1
            let instance = rt.beginStartAttempt(mode: rt.mode, bootLabel: nil, resources: plan, completion: completion)
            rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
            rt.confirmGuestStartup(for: instance, desktopReady: true)
            return true
        }

        let started = expectation(description: "account upgrade finishes and boots")
        rt.start { result in
            if case .failure(let error) = result { XCTFail("unexpected start failure: \(error)") }
            started.fulfill()
        }

        // Provisioning VM must be cancelled and account upgrade must wait until it releases.
        try await waitUntil { await worker.provisionCancelled }
        XCTAssertEqual(upgradeRuns, 0, "account upgrade must not start before background provisioning VM releases")

        await worker.releaseCancel()
        await fulfillment(of: [started], timeout: 5)

        XCTAssertFalse(upgradeStartedBeforeRelease)
        XCTAssertEqual(upgradeRuns, 1, "account must upgrade even though base is still old")
        XCTAssertEqual(ordinaryBoots, 1)
        XCTAssertEqual(try model.store.load(rt.id).effectiveBaseDiskID, newDiskID)
        XCTAssertEqual(model.store.baseInfo?.diskID, oldDiskID,
                       "background base provisioning must stay parked while account is running")
        XCTAssertEqual(model.baseSetup.backgroundPhase, .waitingForIdle)
        let provisionsWhileRunning = await worker.provisionCalls
        XCTAssertEqual(provisionsWhileRunning, 1)

        // Once the account stops, background base provisioning resumes automatically and commits newDiskID.
        await worker.clearSuspension()
        rt.teardown(error: nil)
        try await waitUntil { model.store.baseInfo?.diskID == newDiskID }
        let totalDownloads = await worker.downloadCalls
        // 1 system download + 1 upgrade package prepare; no redundant second system download.
        XCTAssertEqual(totalDownloads, 2)
        let totalProvisions = await worker.provisionCalls
        XCTAssertEqual(totalProvisions, 2)
    }

    func testNotifyResourceAvailabilityChangedResumesFromIdleAfterAccountsStop() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID, version: "13.20261213.1")
        let worker = ControlledBackgroundWorker(newDiskID: newDiskID)
        let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, oldVersion: "13.20261204.1",
                                                     manifest: manifest, worker: worker)
        defer { dispose(model, rt, root) }

        // Simulate an account already running while baseSetup is still .idle (e.g. after a prior yield/cancel).
        boot(rt)
        XCTAssertEqual(model.baseSetup.backgroundPhase, .idle)

        // While the account is running, notifyResourceAvailabilityChanged must stay .idle.
        model.baseSetup.notifyResourceAvailabilityChanged()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.baseSetup.backgroundPhase, .idle)
        let downloadsWhileRunning = await worker.downloadCalls
        XCTAssertEqual(downloadsWhileRunning, 0)

        // When the account stops, notifyResourceAvailabilityChanged from .idle must kick off
        // background download + provisioning and commit the new base.
        rt.teardown(error: nil)
        // Publishing the template precedes completion of the background task.
        try await waitUntil {
            model.store.baseInfo?.diskID == newDiskID && model.baseSetup.backgroundPhase == .idle
        }
        let provisionsAfterStop = await worker.provisionCalls
        XCTAssertEqual(provisionsAfterStop, 1)
    }

    func testRetryBackgroundBaseUpdateRecoversFromFailedAndInsufficientSpace() async throws {
        let oldDiskID = String(repeating: "1", count: 64)
        let newDiskID = String(repeating: "2", count: 64)
        let manifest = try makeManifest(diskID: newDiskID, version: "13.20261213.1")

        // Subcase A: retry from .failed while an account is running -> downloads immediately,
        // parks in .waitingForIdle, and commits once the account stops.
        do {
            let worker = ControlledBackgroundWorker(
                newDiskID: newDiskID,
                downloadError: ComponentDownloader.Failure.invalidCacheEntry
            )
            let (model, rt, root) = try makeModelFixture(oldDiskID: oldDiskID, oldVersion: "13.20261204.1",
                                                         manifest: manifest, worker: worker)
            defer { dispose(model, rt, root) }

            boot(rt)
            model.prepareRuntimeOnFirstWindow()
            try await waitUntil {
                if case .failed = model.baseSetup.backgroundPhase { return true }
                return false
            }

            await worker.setDownloadError(nil)
            model.retryBackgroundBaseUpdate()
            try await waitUntil { model.baseSetup.backgroundPhase == .waitingForIdle }
            XCTAssertEqual(model.store.baseInfo?.diskID, oldDiskID)

            rt.teardown(error: nil)
            try await waitUntil { model.store.baseInfo?.diskID == newDiskID }
            XCTAssertEqual(model.baseSetup.backgroundPhase, .idle)
        }

        // Subcase B: retry from .pausedInsufficientDiskSpace after disk space recovers.
        do {
            let meter = DiskSpaceMeter(1_000_000_000)
            let worker = ControlledBackgroundWorker(newDiskID: newDiskID)
            let (store, cache, root) = try makeStoreFixture(oldDiskID: oldDiskID, oldVersion: "13.20261204.1")
            defer { try? FileManager.default.removeItem(at: root) }

            let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
                manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker,
                freeBytes: { _ in meter.available }
            )) { _ in }
            setup.startBackgroundIfNeeded()
            await setup.waitUntilStopped()
            XCTAssertEqual(setup.backgroundPhase, .pausedInsufficientDiskSpace(
                required: manifest.requiredFreeBytes, available: 1_000_000_000
            ))

            // Retrying while still short stays paused without spinning or redownloading.
            setup.retryBackgroundUpdate()
            await setup.waitUntilStopped()
            XCTAssertEqual(setup.backgroundPhase, .pausedInsufficientDiskSpace(
                required: manifest.requiredFreeBytes, available: 1_000_000_000
            ))
            let downloadsStillShort = await worker.downloadCalls
            XCTAssertEqual(downloadsStillShort, 1)

            // Retrying after space recovers reuses verified components and commits.
            meter.set(manifest.requiredFreeBytes + 1_000_000_000)
            setup.retryBackgroundUpdate()
            await setup.waitUntilStopped()
            XCTAssertEqual(setup.backgroundPhase, .idle)
            XCTAssertEqual(store.baseInfo?.diskID, newDiskID)
            let downloadsAfterRetry = await worker.downloadCalls
            XCTAssertEqual(downloadsAfterRetry, 1)
        }
    }

    // MARK: - Fixtures

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeManifest(diskID: String, version: String? = nil,
                              overrideSupersedes: [String]?? = nil,
                              claudeRawData: Data? = nil) throws -> RuntimeManifest {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
        var data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        data["disk_id"] = diskID
        if let version { data["manifest_version"] = version }
        if let overrideSupersedes {
            if let list = overrideSupersedes { data["supersedes_disk_ids"] = list }
            else { data.removeValue(forKey: "supersedes_disk_ids") }
        }
        if let claudeRawData {
            var claude = try XCTUnwrap(data["claude_code"] as? [String: Any])
            claude["raw_sha256"] = sha256Hex(claudeRawData)
            claude["raw_size_bytes"] = claudeRawData.count
            data["claude_code"] = claude
        }
        return try JSONDecoder().decode(RuntimeManifest.self, from: JSONSerialization.data(withJSONObject: data))
    }

    private func commitFixtureBase(in store: AccountStore, diskID: String, version: String = "0.1.27",
                                   payload: String = "old-base-disk") throws {
        let staging = store.paths.baseStagingDir(UUID())
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let bytes = Data(payload.utf8)
        let hash = sha256Hex(bytes)
        try bytes.write(to: staging.appendingPathComponent(BaseManifest.diskName))
        try bytes.write(to: staging.appendingPathComponent(BaseManifest.efiName))
        try BaseManifest(version: version, diskID: diskID, diskSHA256: hash,
                         diskSize: UInt64(bytes.count), efiSHA256: hash).encoded()
            .write(to: staging.appendingPathComponent(BaseManifest.manifestName))
        try store.commitBaseStaging(staging, expectedDiskID: diskID, isCancelled: { false })
    }

    private func installFixtureClaude(in paths: CCHPaths, version: String) throws {
        let versionDir = paths.claudeVersionsDir.appendingPathComponent(version, isDirectory: true)
        try FileManager.default.createDirectory(at: versionDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let bin = versionDir.appendingPathComponent("claude")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bin.path)
        try Data("\(version)\n".utf8).write(to: paths.claudeCurrentFile)
    }

    private func makeStoreFixture(oldDiskID: String, oldVersion: String = "0.1.27") throws -> (AccountStore, ClaudeCache, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("base-bg-store-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        try commitFixtureBase(in: store, diskID: oldDiskID, version: oldVersion)
        try installFixtureClaude(in: paths, version: makeManifest(diskID: oldDiskID).claudeCode.version)
        return (store, ClaudeCache(paths: paths), root)
    }

    private func makeModelFixture(oldDiskID: String, oldVersion: String = "0.1.27",
                                  manifest: RuntimeManifest,
                                  worker: ControlledBackgroundWorker,
                                  prewritePaused: Bool = false,
                                  prewritePartial: Bool = false) throws -> (AppModel, AccountRuntime, URL) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("base-bg-model-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        try commitFixtureBase(in: store, diskID: oldDiskID, version: oldVersion)
        try installFixtureClaude(in: paths, version: manifest.claudeCode.version)
        if prewritePaused {
            try FileOps.writeAtomically(Data("paused\n".utf8),
                                        to: paths.runDir.appendingPathComponent("base-paused"), mode: 0o600)
        }
        if prewritePartial {
            try FileManager.default.createDirectory(at: paths.downloadsPartDir, withIntermediateDirectories: true)
            let part = paths.downloadsPartDir.appendingPathComponent(String(repeating: "a", count: 64) + ".part")
            try Data("partial-bytes".utf8).write(to: part)
        }
        let id = try XCTUnwrap(AccountID("existing"))
        _ = try store.create(id: id, displayName: "已有账号",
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

final class UnstoppedProvisioningMachine: @unchecked Sendable {
    var stopped = false
}

actor ControlledBackgroundWorker: ComponentDownloaderProtocol, LocalProvisionerProtocol, GuestBinProviding {
    let newDiskID: String
    let suspendDownload: Bool
    var suspendStage: ProvisioningStage?
    let delayCancelRelease: Bool
    var downloadError: Error?
    let corruptProvision: Bool
    var transientDownloadFailures: Int
    var throwBusyYieldOnce: Bool
    let claudeMedia: Data?
    /// The next provisioning VM never confirms its stop (#480).
    var unstoppedOnce: UnstoppedProvisioningMachine?
    /// The suspended provisioning VM goes unstopped only when cancelled (takeover/shutdown).
    var unstoppedOnCancel: UnstoppedProvisioningMachine?

    var downloadCalls = 0
    var provisionCalls = 0
    var collectCalls = 0
    var provisionCancelled = false
    var cancelReleased = false
    private var provisionContinuation: CheckedContinuation<Void, Error>?
    private var provisionReleased = false
    private var cancelReleaseContinuation: CheckedContinuation<Void, Never>?

    init(newDiskID: String, suspendDownload: Bool = false, suspendStage: ProvisioningStage? = nil,
         delayCancelRelease: Bool = false, downloadError: Error? = nil,
         corruptProvision: Bool = false, transientDownloadFailures: Int = 0,
         throwBusyYieldOnce: Bool = false, claudeMedia: Data? = nil,
         unstoppedOnce: UnstoppedProvisioningMachine? = nil,
         unstoppedOnCancel: UnstoppedProvisioningMachine? = nil) {
        self.newDiskID = newDiskID
        self.suspendDownload = suspendDownload
        self.suspendStage = suspendStage
        self.delayCancelRelease = delayCancelRelease
        self.downloadError = downloadError
        self.corruptProvision = corruptProvision
        self.transientDownloadFailures = transientDownloadFailures
        self.throwBusyYieldOnce = throwBusyYieldOnce
        self.claudeMedia = claudeMedia
        self.unstoppedOnce = unstoppedOnce
        self.unstoppedOnCancel = unstoppedOnCancel
    }

    func releaseProvision() {
        provisionReleased = true
        provisionContinuation?.resume()
        provisionContinuation = nil
    }

    func releaseCancel() {
        cancelReleased = true
        cancelReleaseContinuation?.resume()
        cancelReleaseContinuation = nil
    }

    func clearSuspension() {
        suspendStage = nil
        provisionReleased = true
        provisionCancelled = false
    }

    func setDownloadError(_ error: Error?) {
        downloadError = error
    }

    func prepareUpgradePackages(_ upgrade: AccountUpgrade, allowDownload: Bool) async throws -> Bool {
        guard allowDownload else { return false }
        downloadCalls += 1
        if suspendDownload { try await Task.sleep(for: .seconds(30)) }
        if transientDownloadFailures > 0 {
            transientDownloadFailures -= 1
            throw ComponentDownloader.Failure.sourcesExhausted([.init(host: "deb.debian.org", statusOrReason: "离线",
                                                                      category: .transientNetwork)])
        }
        return true
    }

    func prepareSystemComponents(_ manifest: RuntimeManifest,
        progress: @escaping @Sendable (ComponentDownloadProgress) -> Void) async throws -> PreparedSystemComponents {
        downloadCalls += 1
        if suspendDownload {
            try await Task.sleep(for: .seconds(30))
        }
        if transientDownloadFailures > 0 {
            transientDownloadFailures -= 1
            throw ComponentDownloader.Failure.sourcesExhausted([.init(host: "deb.debian.org", statusOrReason: "离线",
                                                                      category: .transientNetwork)])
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
        if let claudeMedia {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-claude-\(UUID())")
            try FileOps.writeAtomically(claudeMedia, to: file, mode: 0o600)
            return .raw(file)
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
        if throwBusyYieldOnce {
            throwBusyYieldOnce = false
            throw BaseSetup.ResourceBusyYield()
        }
        if let machine = unstoppedOnce {
            unstoppedOnce = nil
            try Data("half-written".utf8).write(to: stagingDir.appendingPathComponent("disk.raw"))
            await MainActor.run {
                _ = MediaOccupancy.shared.hold(instance: ObjectIdentifier(machine), media: [stagingDir], permit: nil,
                                               retaining: [machine], isTerminal: { machine.stopped })
            }
            throw ProvisioningError.stopUnconfirmed
        }
        if let stage = suspendStage, !provisionReleased {
            progress(.init(stage: stage, fractionCompleted: stage == .verifying ? 0.92 : 0.5))
            do {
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
            } catch is CancellationError {
                provisionCancelled = true
                if delayCancelRelease && !cancelReleased {
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        if cancelReleased { c.resume() } else { cancelReleaseContinuation = c }
                    }
                }
                if let machine = unstoppedOnCancel {
                    unstoppedOnCancel = nil
                    await MainActor.run {
                        _ = MediaOccupancy.shared.hold(instance: ObjectIdentifier(machine), media: [stagingDir], permit: nil,
                                                       retaining: [machine], isTerminal: { machine.stopped })
                    }
                    throw ProvisioningError.stopUnconfirmed
                }
                throw CancellationError()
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
        try BaseManifest(version: "13.20261211.1", diskID: newDiskID, diskSHA256: hash,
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

/// Minimal local HTTP origin serving a fixed body on 127.0.0.1 for real ComponentDownloader checksum tests.
private final class BadChecksumHTTPOrigin: @unchecked Sendable {
    let body: Data
    private let listener: NWListener
    private let queue = DispatchQueue(label: "cch.bad-checksum-origin")
    private let lock = NSLock()
    private var _paths: [String] = []
    private var connections: [NWConnection] = []
    private(set) var port: UInt16 = 0

    var paths: [String] { lock.lock(); defer { lock.unlock() }; return _paths }
    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

    init(body: Data) throws {
        self.body = body
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 10)
        port = listener.port?.rawValue ?? 0
    }

    func stop() {
        listener.cancel()
        lock.lock(); let open = connections; connections = []; lock.unlock()
        open.forEach { $0.cancel() }
    }

    private func accept(_ c: NWConnection) {
        lock.lock(); connections.append(c); lock.unlock()
        c.start(queue: queue)
        readRequest(c, Data())
    }

    private func readRequest(_ c: NWConnection, _ buf: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            var acc = buf
            if let data { acc.append(data) }
            if let end = acc.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: acc[..<end.lowerBound], as: UTF8.self)
                let path = header.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                self.lock.lock(); self._paths.append(path); self.lock.unlock()
                let head = "HTTP/1.1 200 OK\r\nContent-Length: \(self.body.count)\r\nConnection: close\r\n\r\n"
                var response = Data(head.utf8)
                response.append(self.body)
                c.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    c.cancel()
                })
            } else if !done, error == nil {
                self.readRequest(c, acc)
            }
        }
    }
}

private final class DiskSpaceMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: UInt64

    init(_ initial: UInt64) { bytes = initial }

    var available: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return bytes
    }

    func set(_ newValue: UInt64) {
        lock.lock()
        bytes = newValue
        lock.unlock()
    }
}

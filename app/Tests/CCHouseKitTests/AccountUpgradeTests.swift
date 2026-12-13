import CCHCore
import CryptoKit
import Virtualization
import XCTest
@testable import CCHouseKit

final class AccountUpgradeTests: XCTestCase {
    private let id = AccountID("upgrade")!
    private let target = String(repeating: "a", count: 64)
    private let original = Data("original".utf8)

    private func fixture(pendingBinding: Bool = false) throws -> AccountStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: FileSecretStore(root: root))
        try store.prepareDirectories()
        let hash = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        try original.write(to: paths.baseDisk)
        try original.write(to: paths.baseEFI)
        try BaseManifest(version: "13.20261204.1", diskID: hash, diskSHA256: hash,
                         diskSize: UInt64(original.count), efiSHA256: hash).encoded().write(to: paths.baseManifest)
        _ = try store.create(id: id, displayName: "升级",
                             network: pendingBinding ? .fixedNode : .offline, node: nil, secret: nil, probe: nil,
                             allowPendingFixedNode: pendingBinding)
        return store
    }

    private func begin(_ store: AccountStore) throws -> AccountTxn.Permit {
        let permit = try XCTUnwrap(store.reserve(.desktopApps, for: id))
        try store.beginUpgrade(permit, target: target)
        XCTAssertThrowsError(try store.load(id))
        let file = try FileHandle(forWritingTo: store.paths.disk(id))
        try file.write(contentsOf: Data("changed".utf8))
        try file.close()
        return permit
    }

    private func relaunch(_ store: AccountStore) -> AccountStore {
        let fresh = AccountStore(paths: store.paths, secrets: FileSecretStore(root: store.paths.root))
        _ = fresh.recoverInterruptedTransactions()
        return fresh
    }

    func testInterruptedUpgradeRestoresBeforeBootAndRebindsOnce() throws {
        let store = try fixture(), paths = store.paths
        let before = try XCTUnwrap(DesktopAppRegistration.read(in: paths.accountDir(id)))
        _ = try begin(store)
        let reopened = relaunch(store)
        XCTAssertNil(try reopened.load(id).effectiveBaseDiskID)
        XCTAssertEqual(try Data(contentsOf: paths.disk(id)), original)
        let after = try XCTUnwrap(DesktopAppRegistration.read(in: paths.accountDir(id)))
        XCTAssertEqual(after.accountInstance, before.accountInstance)
        XCTAssertEqual(after.diskGeneration, before.diskGeneration)
        XCTAssertNotEqual(after.disk, before.disk)
        XCTAssertEqual(after.disk, try DesktopDiskIdentity(disk: paths.disk(id)))
        XCTAssertEqual(try relaunch(reopened).load(id), try reopened.load(id))
        XCTAssertEqual(after, try DesktopAppRegistration.read(in: paths.accountDir(id)))
    }

    func testCommitSurvivesCleanupInterruptionAndResetClearsEffectiveID() throws {
        let store = try fixture(), paths = store.paths
        let before = try store.load(id), disk = try DesktopDiskIdentity(disk: paths.disk(id))
        let permit = try begin(store)
        try store.commitUpgrade(permit, target: target)
        let fresh = relaunch(store)
        let config = try fresh.load(id)
        XCTAssertEqual(config.baseDiskID, before.baseDiskID)
        XCTAssertEqual(config.desktopDiskID, target)
        XCTAssertEqual(try DesktopDiskIdentity(disk: paths.disk(id)), disk)
        XCTAssertNotEqual(try Data(contentsOf: paths.disk(id)), original)
        XCTAssertFalse(fresh.transactionPending(id))
        let reset = try fresh.reset(id)
        XCTAssertNil(reset.effectiveBaseDiskID)
        XCTAssertEqual(reset.desktopDiskID, before.baseDiskID)
    }

    func testForeignDiskBlocksRecoveryAndBoot() throws {
        let store = try fixture()
        _ = try begin(store)
        let disk = store.paths.disk(id), replacement = Data("foreign".utf8)
        try FileOps.writeAtomically(replacement, to: disk)
        XCTAssertThrowsError(try relaunch(store).load(id))
        XCTAssertEqual(try Data(contentsOf: disk), replacement)
    }

    func testInterruptedBetweenSwapAndRebindDoesNotSwapBack() throws {
        let store = try fixture(), paths = store.paths
        _ = try begin(store)
        let disk = paths.disk(id)
        let backup = paths.accountsDir.appendingPathComponent(".txn/upgrade/backup.raw")
        let restored = try DesktopDiskIdentity(disk: backup)
        XCTAssertEqual(renamex_np(disk.path, backup.path, UInt32(RENAME_SWAP)), 0)
        XCTAssertNil(try relaunch(store).load(id).effectiveBaseDiskID)
        XCTAssertEqual(try DesktopAppRegistration.read(in: paths.accountDir(id))?.disk, restored)
        XCTAssertEqual(try DesktopDiskIdentity(disk: disk), restored)
        XCTAssertEqual(try Data(contentsOf: disk), original)
    }

    func testPendingJobAndChangedAccountInstanceAreNotAdmitted() throws {
        let store = try fixture(), paths = store.paths
        let directory = paths.accountDir(id)
        var registration = try XCTUnwrap(DesktopAppRegistration.read(in: directory))
        registration.neverAdmitted = false
        registration.pending = .init(jobID: DesktopGuest.newID(), kind: .install)
        try registration.write(in: directory)
        let permit = try XCTUnwrap(store.reserve(.desktopApps, for: id))
        XCTAssertThrowsError(try store.beginUpgrade(permit, target: target))
        XCTAssertFalse(store.transactionPending(id))
        registration.pending = nil
        try registration.write(in: directory)
        try store.beginUpgrade(permit, target: target)
        try DesktopAppRegistration.recordFreshClone(in: directory)
        XCTAssertThrowsError(try store.commitUpgrade(permit, target: target))
        XCTAssertThrowsError(try relaunch(store).load(id))
        XCTAssertNotEqual(try DesktopAppRegistration.read(in: directory)?.accountInstance, registration.accountInstance)
    }

    func testChangedBackupBlocksCommitAndRestore() throws {
        let store = try fixture()
        let permit = try begin(store)
        let backup = store.paths.accountsDir.appendingPathComponent(".txn/upgrade/backup.raw")
        try FileOps.writeAtomically(Data("foreign".utf8), to: backup)
        XCTAssertThrowsError(try store.commitUpgrade(permit, target: target))
        XCTAssertThrowsError(try relaunch(store).load(id))
        XCTAssertTrue(store.transactionPending(id))
    }

    func testWrongTargetCannotCommitOrBeSaved() throws {
        let store = try fixture()
        var config = try store.load(id)
        config.effectiveBaseDiskID = target
        XCTAssertThrowsError(try store.save(config))
        let permit = try begin(store)
        XCTAssertThrowsError(try store.commitUpgrade(permit, target: String(repeating: "b", count: 64)))
        XCTAssertNil(try relaunch(store).load(id).effectiveBaseDiskID)
    }

    func testMaintenanceBootHasOnlyTheAccountDiskAndReadOnlyBin() throws {
        let store = try fixture(), paths = store.paths
        XCTAssertEqual(truncate(paths.disk(id).path, 4 << 20), 0)
        let files = LinuxBootFiles(partitionID: UUID(), kernel: paths.baseDisk, initrd: paths.baseEFI)
        let boot = AccountUpgrade.Boot(files: files, bin: paths.baseDir)
        let inputs = VMFactory.Inputs(config: try store.load(id), paths: paths, network: .offline,
                                      displayPixels: CGSize(width: 1280, height: 800), consoleLog: paths.baseDisk,
                                      guestBinDir: boot.bin, desktopMaintenance: true, upgrade: boot)
        let vm = try VMFactory.buildConfiguration(inputs).config
        let loader = try XCTUnwrap(vm.bootLoader as? VZLinuxBootLoader)
        for service in ["getty@tty1", "serial-getty@hvc0", "ssh", "cch-ssh-hostkeys"] {
            XCTAssertTrue(loader.commandLine.contains("systemd.mask=\(service).service"))
        }
        XCTAssertTrue(vm.networkDevices.isEmpty && vm.socketDevices.isEmpty && vm.graphicsDevices.isEmpty)
        XCTAssertEqual(vm.storageDevices.count, 1)
        XCTAssertEqual(vm.directorySharingDevices.count, 1)
        let device = try XCTUnwrap(vm.directorySharingDevices.first as? VZVirtioFileSystemDeviceConfiguration)
        XCTAssertEqual(device.tag, "cchbin")
        XCTAssertTrue(try XCTUnwrap(device.share as? VZSingleDirectoryShare).directory.isReadOnly)
        var bad = inputs
        bad.guestBinDir = nil
        XCTAssertThrowsError(try VMFactory.buildConfiguration(bad))
    }

    func testNoSourceIDRequiredAndNoSecondUpgrade() throws {
        var config = try fixture().load(id)
        config.baseDiskID = nil
        XCTAssertTrue(config.needsSystemUpgrade(to: target))
        config.effectiveBaseDiskID = target
        XCTAssertFalse(config.needsSystemUpgrade(to: target))
        let decoded = try AccountConfig.decode(config.encoded())
        XCTAssertNil(decoded.baseDiskID)
        XCTAssertEqual(decoded.desktopDiskID, target)
    }

    func testPreparingRollbackDiscardsIncompleteCloneWithoutSwappingDisk() throws {
        let store = try fixture(), paths = store.paths
        let before = try store.load(id), disk = try DesktopDiskIdentity(disk: paths.disk(id))
        let permit = try XCTUnwrap(store.reserve(.desktopApps, for: id))
        let directory = try store.beginUpgrade(permit, target: target)
        let journal = directory.appendingPathComponent("op.json")
        var record = try JSONDecoder().decode(AccountTxn.Journal.self, from: Data(contentsOf: journal))
        record.phase = .preparing
        record.upgrade = nil
        try JSONEncoder().encode(record).write(to: journal)
        try Data("incomplete".utf8).write(to: directory.appendingPathComponent("backup.raw"))
        let fresh = relaunch(store)
        XCTAssertEqual(try fresh.load(id), before)
        XCTAssertEqual(try DesktopDiskIdentity(disk: paths.disk(id)), disk)
        XCTAssertEqual(try Data(contentsOf: paths.disk(id)), original)
        XCTAssertFalse(fresh.transactionPending(id))
    }

    func testClosingWritesBetweenSwapAndRebindLeavesRegistrationForRelaunch() throws {
        let store = try fixture(), paths = store.paths
        let before = try DesktopAppRegistration.read(in: paths.accountDir(id))
        let permit = try begin(store)
        store.diskCheckpoint = { [weak store] step in
            if step == "upgrade.swapped" { store?.closeAccountWrites() }
        }
        XCTAssertThrowsError(try store.recoverAccount(id, owner: permit))
        XCTAssertEqual(try DesktopAppRegistration.read(in: paths.accountDir(id)), before)
        XCTAssertNil(try relaunch(store).load(id).effectiveBaseDiskID)
        XCTAssertEqual(try DesktopAppRegistration.read(in: paths.accountDir(id))?.disk,
                       try DesktopDiskIdentity(disk: paths.disk(id)))
    }

    @MainActor
    private func runtime(_ store: AccountStore) throws -> AccountRuntime {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: file))
        let rt = AccountRuntime(config: try store.load(id), store: store)
        rt.upgradeManifest = { manifest }
        rt.prepareUpgradePackages = { _ in true }
        return rt
    }

    @MainActor
    func testExit78RestoresAndJoinsStartsForOneOrdinaryBoot() async throws {
        // A pending binding stops ordinary startup after its upgrade gate, before a live VM.
        let store = try fixture(pendingBinding: true), rt = try runtime(store)
        var runs = 0, results = [String]()
        let done = expectation(description: "both callers receive the normal startup result")
        done.expectedFulfillmentCount = 2
        rt.runUpgradeForTesting = { step in
            runs += 1
            XCTAssertTrue(store.transactionPending(self.id))
            step("isolation-network")
            step("user input\nprivate")
            step("paths")
            return .init(sawCompletionMarker: false, scriptExitCode: 78, didShutDownCleanly: true)
        }
        for _ in 0..<2 {
            rt.start { result in
                if case .failure(let error) = result { results.append(String(describing: error)) }
                done.fulfill()
            }
        }
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(rt.lifecycleRefusal, "正在启动…")
        XCTAssertEqual(rt.operationStatus, "正在启动…")
        XCTAssertNil(rt.beginOperation(.reset))
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(runs, 1)
        XCTAssertEqual(rt.systemUpgradeSkip, .modified)
        XCTAssertEqual(results, Array(repeating: "该账号尚未绑定网络，请先点击「绑定网络」", count: 2))
        XCTAssertNil(try store.load(id).effectiveBaseDiskID)
        let file = store.paths.logsDir(id).appendingPathComponent("upgrade.log")
        let log = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(log.contains("isolation-network") && log.contains("paths") && log.contains("78"))
        XCTAssertFalse(log.contains("user") || log.contains("private"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
    }

    @MainActor
    func testForceStopCancelsJoinedStartsAndRestoresBeforeCompletion() async throws {
        let store = try fixture(), rt = try runtime(store)
        let running = expectation(description: "maintenance")
        let stopped = expectation(description: "settled")
        var cancelled = 0
        rt.runUpgradeForTesting = { _ in
            let disk = try FileHandle(forWritingTo: store.paths.disk(self.id))
            try disk.write(contentsOf: Data("modified".utf8))
            try disk.close()
            running.fulfill()
            try await Task.sleep(for: .seconds(30))
            throw CancellationError()
        }
        let waiter: (Result<Void, Error>) -> Void = {
            if case .failure(is CancellationError) = $0 { cancelled += 1 }
        }
        rt.start(completion: waiter)
        await fulfillment(of: [running], timeout: 5)
        rt.start(completion: waiter)
        XCTAssertTrue(rt.stop(force: true) { stopped.fulfill() })
        await fulfillment(of: [stopped], timeout: 5)
        XCTAssertEqual(cancelled, 2)
        XCTAssertNil(rt.operation)
        XCTAssertNil(rt.lifecycleRefusal)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), original)
        XCTAssertNil(try store.load(id).effectiveBaseDiskID)
    }

    @MainActor
    func testCategory1HostSpaceAndDownloadFailuresDoNotLockRetry() async throws {
        let cases: [(name: String, error: Error, expected: String)] = [
            (
                "hostSpace",
                ComponentDownloader.Failure.insufficientDiskSpace(required: 2_000_000_001, available: 1_000_000_000),
                "Mac 空间不足，还需 2 GB"
            ),
            (
                "urlError",
                URLError(.notConnectedToInternet),
                "更新组件下载失败，请检查网络后重新启动"
            ),
            (
                "sourcesExhausted",
                ComponentDownloader.Failure.sourcesExhausted([
                    .init(host: "deb.debian.org", statusOrReason: "离线", category: .transientNetwork)
                ]),
                "更新组件下载失败，请检查网络后重新启动"
            ),
        ]

        for testCase in cases {
            let store = try fixture(pendingBinding: true), rt = try runtime(store)
            var prepareCalls = 0, upgradeRuns = 0
            rt.prepareUpgradePackages = { _ in
                XCTAssertFalse(store.transactionPending(self.id), testCase.name)
                prepareCalls += 1
                if prepareCalls == 1 { throw testCase.error }
                return true
            }
            rt.runUpgradeForTesting = { _ in
                upgradeRuns += 1
                return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
            }

            let firstDone = expectation(description: "\(testCase.name) first fail")
            rt.start { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(String(describing: error), testCase.expected, testCase.name)
                } else {
                    XCTFail("unexpected success for \(testCase.name)")
                }
                firstDone.fulfill()
            }
            await fulfillment(of: [firstDone], timeout: 5)
            XCTAssertEqual(rt.lastError, testCase.expected, testCase.name)
            XCTAssertNil(rt.systemUpgradeSkip, testCase.name)
            XCTAssertEqual(prepareCalls, 1, testCase.name)
            XCTAssertEqual(upgradeRuns, 0, testCase.name)
            XCTAssertFalse(store.transactionPending(id), testCase.name)
            XCTAssertNil(try store.load(id).effectiveBaseDiskID, testCase.name)

            let secondDone = expectation(description: "\(testCase.name) retry commit")
            rt.start { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(String(describing: error), "该账号尚未绑定网络，请先点击「绑定网络」", testCase.name)
                } else {
                    XCTFail("pending binding admitted for \(testCase.name)")
                }
                secondDone.fulfill()
            }
            await fulfillment(of: [secondDone], timeout: 5)
            XCTAssertEqual(prepareCalls, 2, testCase.name)
            XCTAssertEqual(upgradeRuns, 1, testCase.name)
            XCTAssertNil(rt.systemUpgradeSkip, testCase.name)
            XCTAssertEqual(try store.load(id).effectiveBaseDiskID, rt.upgradeManifest()?.diskID, testCase.name)
        }
    }

    @MainActor
    func testCategory1CancellationBeforeMaintenanceBootDoesNotLockRetry() async throws {
        let store = try fixture(pendingBinding: true), rt = try runtime(store)
        var prepareCalls = 0, upgradeRuns = 0
        let enteredPrepare = expectation(description: "entered prepare")
        let stopped = expectation(description: "cancelled before maintenance")
        var firstResult: Result<Void, Error>?

        rt.prepareUpgradePackages = { _ in
            prepareCalls += 1
            if prepareCalls == 1 {
                enteredPrepare.fulfill()
                try await Task.sleep(for: .seconds(30))
            }
            return true
        }
        rt.runUpgradeForTesting = { _ in
            upgradeRuns += 1
            return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
        }

        rt.start { firstResult = $0 }
        await fulfillment(of: [enteredPrepare], timeout: 5)
        XCTAssertTrue(rt.stop(force: true) { stopped.fulfill() })
        await fulfillment(of: [stopped], timeout: 5)
        if case .failure(is CancellationError) = firstResult {} else {
            XCTFail("expected CancellationError, got \(String(describing: firstResult))")
        }
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertEqual(upgradeRuns, 0)
        XCTAssertNil(rt.systemUpgradeSkip)
        XCTAssertEqual(rt.vmState, .stopped)

        let secondDone = expectation(description: "retry after pre-boot cancel")
        rt.start { result in
            if case .failure(let error) = result {
                XCTAssertEqual(String(describing: error), "该账号尚未绑定网络，请先点击「绑定网络」")
            } else {
                XCTFail("pending binding admitted")
            }
            secondDone.fulfill()
        }
        await fulfillment(of: [secondDone], timeout: 5)
        XCTAssertEqual(prepareCalls, 2)
        XCTAssertEqual(upgradeRuns, 1)
        XCTAssertNil(rt.systemUpgradeSkip)
        XCTAssertEqual(try store.load(id).effectiveBaseDiskID, rt.upgradeManifest()?.diskID)
    }

    @MainActor
    func testCategory2GuestSpaceSkipsNextOrdinaryBootThenRetriesAfterStop() async throws {
        let store = try fixture(), rt = try runtime(store)
        var prepareCalls = 0, upgradeRuns = 0, ordinaryBoots = 0

        rt.prepareUpgradePackages = { _ in
            XCTAssertFalse(store.transactionPending(self.id))
            prepareCalls += 1
            return true
        }
        rt.runUpgradeForTesting = { step in
            upgradeRuns += 1
            if upgradeRuns == 1 {
                step("disk-short-1")
                return .init(sawCompletionMarker: false, scriptExitCode: 73, didShutDownCleanly: true)
            }
            return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
        }
        rt.onStartVMForTesting = { plan, _, completion in
            ordinaryBoots += 1
            let instance = rt.beginStartAttempt(mode: rt.mode, bootLabel: nil, resources: plan, completion: completion)
            rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
            rt.confirmGuestStartup(for: instance, desktopReady: true)
            return true
        }
        rt.onStopForTesting = { done in done() }

        // 1st start: maintenance hits guest disk shortage (exit 73).
        let firstDone = expectation(description: "guest space failure")
        rt.start { result in
            if case .failure(let error) = result {
                XCTAssertEqual(String(describing: error), "账号磁盘空间不足，还需 1 GB")
            } else {
                XCTFail("expected guest space error")
            }
            firstDone.fulfill()
        }
        await fulfillment(of: [firstDone], timeout: 5)
        XCTAssertEqual(rt.lastError, "账号磁盘空间不足，还需 1 GB")
        XCTAssertNil(rt.systemUpgradeSkip)
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertEqual(upgradeRuns, 1)
        XCTAssertEqual(ordinaryBoots, 0)
        XCTAssertNil(try store.load(id).effectiveBaseDiskID)

        // Pre-boot refusal during ordinary start does not prematurely consume the one-shot bypass.
        rt.hostMemoryPressure = { .critical }
        let blockedDone = expectation(description: "ordinary boot blocked before VM start")
        rt.start { result in
            if case .failure = result {} else { XCTFail("expected critical pressure refusal") }
            blockedDone.fulfill()
        }
        await fulfillment(of: [blockedDone], timeout: 5)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertEqual(upgradeRuns, 1)
        XCTAssertEqual(ordinaryBoots, 0)

        // 2nd start: skips maintenance and performs an ordinary boot so the user can free space.
        rt.hostMemoryPressure = { .normal }
        let secondDone = expectation(description: "ordinary boot after guest space")
        rt.start { result in
            if case .failure(let error) = result { XCTFail("ordinary boot failed: \(error)") }
            secondDone.fulfill()
        }
        await fulfillment(of: [secondDone], timeout: 5)
        XCTAssertEqual(rt.vmState, .running)
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertEqual(upgradeRuns, 1)
        XCTAssertEqual(ordinaryBoots, 1)
        XCTAssertNil(rt.systemUpgradeSkip)

        // Stopping that ordinary VM clears the one-shot bypass.
        let stopped = expectation(description: "ordinary VM stopped")
        XCTAssertTrue(rt.stop { stopped.fulfill() })
        await fulfillment(of: [stopped], timeout: 5)
        XCTAssertEqual(rt.vmState, .stopped)

        // 3rd start: automatically re-enters upgrade and commits.
        let thirdDone = expectation(description: "retry upgrade after stop")
        rt.start { result in
            if case .failure(let error) = result { XCTFail("post-upgrade boot failed: \(error)") }
            thirdDone.fulfill()
        }
        await fulfillment(of: [thirdDone], timeout: 5)
        XCTAssertEqual(prepareCalls, 2)
        XCTAssertEqual(upgradeRuns, 2)
        XCTAssertEqual(ordinaryBoots, 2)
        XCTAssertNil(rt.systemUpgradeSkip)
        XCTAssertEqual(try store.load(id).effectiveBaseDiskID, rt.upgradeManifest()?.diskID)
    }

    @MainActor
    func testCategory3DeterministicOutcomesLockSessionAndClearOnReset() async throws {
        // 1. Outcome.modified (exit 78): session-locked with .modified, cleared on reset.
        do {
            let store = try fixture(pendingBinding: true), rt = try runtime(store)
            var prepareCalls = 0, upgradeRuns = 0
            rt.prepareUpgradePackages = { _ in prepareCalls += 1; return true }
            rt.runUpgradeForTesting = { _ in
                upgradeRuns += 1
                return .init(sawCompletionMarker: false, scriptExitCode: 78, didShutDownCleanly: true)
            }
            let firstDone = expectation(description: "modified skip")
            rt.start { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(String(describing: error), "该账号尚未绑定网络，请先点击「绑定网络」")
                } else { XCTFail("pending binding admitted") }
                firstDone.fulfill()
            }
            await fulfillment(of: [firstDone], timeout: 5)
            XCTAssertEqual(rt.systemUpgradeSkip, .modified)
            XCTAssertEqual(prepareCalls, 1)
            XCTAssertEqual(upgradeRuns, 1)

            // Subsequent start stays locked in the same app session.
            var secondError: String?
            rt.start { if case .failure(let error) = $0 { secondError = String(describing: error) } }
            XCTAssertEqual(secondError, "该账号尚未绑定网络，请先点击「绑定网络」")
            XCTAssertEqual(prepareCalls, 1)
            XCTAssertEqual(upgradeRuns, 1)
            XCTAssertEqual(rt.systemUpgradeSkip, .modified)

            // Resetting the account clears systemUpgradeSkip.
            let permit = try XCTUnwrap(rt.beginOperation(.reset))
            defer { rt.finishOperation(permit) }
            try await rt.resetDisks(owner: permit)
            XCTAssertNil(rt.systemUpgradeSkip)
        }

        // 2. Maintenance crash (non-zero exit) and maintenance timeout: session-locked with .failed.
        for (name, runner) in [
            ("scriptCrash", { @Sendable (_: @escaping @Sendable (String) -> Void) async throws -> ProvisioningResult in
                .init(sawCompletionMarker: false, scriptExitCode: 1, didShutDownCleanly: true)
            }),
            ("timeout", { @Sendable (_: @escaping @Sendable (String) -> Void) async throws -> ProvisioningResult in
                throw ProvisioningError.timedOut
            }),
        ] {
            let store = try fixture(pendingBinding: true), rt = try runtime(store)
            var prepareCalls = 0
            rt.prepareUpgradePackages = { _ in prepareCalls += 1; return true }
            rt.runUpgradeForTesting = runner

            let firstDone = expectation(description: "\(name) failure")
            rt.start { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(String(describing: error), "此账号无法自动更新，已保留原环境。请重新启动账号。", name)
                } else { XCTFail("expected failure for \(name)") }
                firstDone.fulfill()
            }
            await fulfillment(of: [firstDone], timeout: 5)
            XCTAssertEqual(rt.systemUpgradeSkip, .failed, name)
            XCTAssertEqual(prepareCalls, 1, name)

            // Subsequent start skips upgrade and goes directly to ordinary boot.
            var secondError: String?
            rt.start { if case .failure(let error) = $0 { secondError = String(describing: error) } }
            XCTAssertEqual(secondError, "该账号尚未绑定网络，请先点击「绑定网络」", name)
            XCTAssertEqual(prepareCalls, 1, name)
            XCTAssertEqual(rt.systemUpgradeSkip, .failed, name)
        }

        // 3. staleConfig (e.g. empty machineIdB64): session-locked with .failed so next start can proceed.
        do {
            let store = try fixture(pendingBinding: true)
            var cfg = try store.load(id)
            cfg.machineIdB64 = ""
            try store.save(cfg)
            let rt = try runtime(store)
            var prepareCalls = 0
            rt.prepareUpgradePackages = { _ in prepareCalls += 1; return true }

            let firstDone = expectation(description: "staleConfig failure")
            rt.start { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(String(describing: error), "此账号无法自动更新，已保留原环境。请重新启动账号。")
                } else { XCTFail("expected staleConfig failure") }
                firstDone.fulfill()
            }
            await fulfillment(of: [firstDone], timeout: 5)
            XCTAssertEqual(rt.systemUpgradeSkip, .failed)
            XCTAssertEqual(prepareCalls, 1)

            var secondError: String?
            rt.start { if case .failure(let error) = $0 { secondError = String(describing: error) } }
            XCTAssertEqual(secondError, "该账号尚未绑定网络，请先点击「绑定网络」")
            XCTAssertEqual(prepareCalls, 1)
            XCTAssertEqual(rt.systemUpgradeSkip, .failed)
        }
    }

    @MainActor
    func testFailureMessageCopyAndForegroundRetryDelays() async throws {
        XCTAssertEqual(
            AccountUpgrade.failureMessage(URLError(.timedOut)),
            "更新组件下载失败，请检查网络后重新启动"
        )
        XCTAssertEqual(
            AccountUpgrade.failureMessage(ComponentDownloader.Failure.sourcesExhausted([
                .init(host: "deb.debian.org", statusOrReason: "连接超时", category: .transientNetwork)
            ])),
            "更新组件下载失败，请检查网络后重新启动"
        )
        XCTAssertEqual(
            AccountUpgrade.failureMessage(ComponentDownloader.Failure.insufficientDiskSpace(
                required: 2_000_000_001, available: 1_000_000_000
            )),
            "Mac 空间不足，还需 2 GB"
        )
        XCTAssertEqual(
            AccountUpgrade.failureMessage(AccountUpgrade.Outcome.guestSpace(2)),
            "账号磁盘空间不足，还需 2 GB"
        )
        XCTAssertEqual(
            AccountUpgrade.failureMessage(ProvisioningError.invalidComponents),
            "此账号无法自动更新，已保留原环境。请重新启动账号。"
        )
        XCTAssertEqual(AccountUpgrade.foregroundRetryDelays, [.seconds(2), .seconds(5)])

        // Verify preparePackages uses foregroundRetryDelays by default (retries after 1st transient failure).
        final class RetryOnceDownloader: ComponentDownloaderProtocol, @unchecked Sendable {
            private let lock = NSLock()
            private var attempts = 0
            var count: Int { lock.withLock { attempts } }

            func prepareSystemComponents(_ manifest: RuntimeManifest,
                                         progress: @escaping @Sendable (ComponentDownloadProgress) -> Void) async throws -> PreparedSystemComponents {
                throw CancellationError()
            }
            func prepareUpgradePackages(_ upgrade: AccountUpgrade, allowDownload: Bool) async throws -> Bool {
                let n = lock.withLock { attempts += 1; return attempts }
                if n == 1 { throw URLError(.timedOut) }
                return true
            }
            func prepareClaudeCode(_ manifest: RuntimeManifest,
                                   progress: @escaping @Sendable (ComponentDownloadProgress) -> Void) async throws -> PreparedClaudeComponent {
                throw CancellationError()
            }
            func garbageCollect(retaining manifest: RuntimeManifest) async throws {}
        }

        let store = try fixture(), rt = try runtime(store)
        let upgrade = AccountUpgrade(manifest: try XCTUnwrap(rt.upgradeManifest()), paths: store.paths, id: id)
        let mock = RetryOnceDownloader()
        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            let ready = try await upgrade.preparePackages(using: mock, downloadsAllowed: { true })
            XCTAssertTrue(ready)
        }
        XCTAssertEqual(mock.count, 2)
        // Must have slept ~2s (foreground first delay), well below the 15s background first delay.
        XCTAssertGreaterThanOrEqual(elapsed, .seconds(1))
        XCTAssertLessThan(elapsed, .seconds(10))
    }

    @MainActor
    func testPausedMissBootsNormallyThenResumesAndCommitsAfterDownload() async throws {
        let store = try fixture(pendingBinding: true), rt = try runtime(store)
        var downloads = 0, runs = 0
        rt.prepareUpgradePackages = { _ in
            XCTAssertFalse(store.transactionPending(self.id))
            downloads += 1
            return downloads == 2
        }
        rt.runUpgradeForTesting = { _ in
            XCTAssertEqual(downloads, 2)
            XCTAssertTrue(store.transactionPending(self.id))
            runs += 1
            return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
        }
        for attempt in 1...2 {
            let done = expectation(description: "ordinary start")
            rt.start { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(String(describing: error), "该账号尚未绑定网络，请先点击「绑定网络」")
                } else { XCTFail("pending binding admitted") }
                done.fulfill()
            }
            await fulfillment(of: [done], timeout: 5)
            XCTAssertEqual(downloads, attempt)
            XCTAssertEqual(runs, attempt - 1)
            XCTAssertNil(rt.systemUpgradeSkip)
            XCTAssertEqual(try store.load(id).effectiveBaseDiskID, attempt == 1 ? nil : rt.upgradeManifest()?.diskID)
        }
    }

    func testUpgradeLogCreatesMissingLogsDirAndSupportsExistingLogsDir() throws {
        let store = try fixture(), paths = store.paths
        let logsDir = paths.logsDir(id)
        let logFile = logsDir.appendingPathComponent("upgrade.log")
        try FileManager.default.removeItem(at: logsDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: logsDir.path))

        let log = AccountUpgrade.Log()
        log.record("isolation-network")
        log.record("sync")
        log.save(paths: paths, id: id, result: .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true))

        XCTAssertTrue(FileManager.default.fileExists(atPath: logsDir.path))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: logsDir.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: logFile.path)[.posixPermissions] as? Int, 0o600)
        let text = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertTrue(text.contains("CCH-STEP isolation-network") && text.contains("CCH-PROVISIONED"))

        // Existing logs/ with looser permissions (e.g. 0755 from older accounts) must still accept upgrade.log.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: logsDir.path)
        let second = AccountUpgrade.Log()
        second.record("verify")
        second.save(paths: paths, id: id, result: nil)
        let updated = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertTrue(updated.contains("CCH-STEP verify") && updated.contains("maintenance interrupted"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: logFile.path)[.posixPermissions] as? Int, 0o600)
    }

}

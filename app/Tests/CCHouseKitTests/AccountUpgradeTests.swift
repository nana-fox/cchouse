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
        _ = try store.create(id: id, displayName: "升级", tier: .light,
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
    func testSpaceErrorsReachStartAndAllowNextOrdinaryBoot() async throws {
        for guest in [false, true] {
            let store = try fixture(pendingBinding: true), rt = try runtime(store)
            rt.prepareUpgradePackages = { _ in
                XCTAssertFalse(store.transactionPending(self.id))
                if guest { return true }
                throw ComponentDownloader.Failure.insufficientDiskSpace(required: 2_000_000_001, available: 1_000_000_000)
            }
            rt.runUpgradeForTesting = { step in
                step("disk-short-1")
                return .init(sawCompletionMarker: false, scriptExitCode: 73, didShutDownCleanly: true)
            }
            let expected = guest ? "账号磁盘空间不足，还需 1 GB" : "Mac 空间不足，还需 2 GB"
            let done = expectation(description: "space")
            rt.start { result in
                if case .failure(let error) = result { XCTAssertEqual(String(describing: error), expected) }
                else { XCTFail("unexpected success") }
                done.fulfill()
            }
            await fulfillment(of: [done], timeout: 5)
            XCTAssertEqual(rt.lastError, expected)
            XCTAssertFalse(store.transactionPending(id))
            XCTAssertNil(try store.load(id).effectiveBaseDiskID)
            rt.prepareUpgradePackages = { _ in XCTFail("repeated upgrade"); return false }
            var ordinary: String?
            rt.start { if case .failure(let error) = $0 { ordinary = String(describing: error) } }
            XCTAssertEqual(ordinary, "该账号尚未绑定网络，请先点击「绑定网络」")
        }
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

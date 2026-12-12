import CCHCore
import CryptoKit
import Virtualization
import XCTest
@testable import CCHouseKit

final class AccountUpgradeTests: XCTestCase {
    private let id = AccountID("upgrade")!
    private let target = String(repeating: "a", count: 64)
    private let original = Data("original".utf8)

    private func fixture() throws -> AccountStore {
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
        _ = try store.create(id: id, displayName: "升级", tier: .light, network: .offline,
                             node: nil, secret: nil, probe: nil)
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
}

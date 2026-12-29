import AppKit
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

    func testBrowserVersionSurvivesConfigRoundTripAndIsAbsentOnLegacyDisks() throws {
        let config = try fixture().load(id)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: config.encoded()) as? [String: Any])
        XCTAssertNil(json["browser_version"])
        json["browser_version"] = "156.0.8078.159-1~deb13u1"
        let restored = try AccountConfig.decode(JSONSerialization.data(withJSONObject: json))
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: restored.encoded()) as? [String: Any])
        XCTAssertEqual(result["browser_version"] as? String, "156.0.8078.159-1~deb13u1")
    }

    private let first = "156.0.8078.114-1~deb13u1"
    private let previous = "156.0.8078.149-1~deb13u1"
    private let latest = "156.0.8078.159-1~deb13u1"
    private let newer = "156.0.8078.160-1~deb13u1"

    func testBrowserCommitPreservesBaseIdentityAndCannotRepeatOrBeForged() throws {
        for source in [first, previous] {
            let store = try fixture()
            if source == previous {
                let owner = try begin(store)
                try store.commitUpgrade(owner, target: target)
                _ = try store.recoverAccount(id, owner: owner)
                store.release(owner)
            }
            let before = try store.load(id)
            let permit = try XCTUnwrap(store.reserve(.desktopApps, for: id))
            let plan = AccountTxn.UpgradePlan.browser(.init(source: source, target: latest))
            try store.beginUpgrade(permit, plan: plan)
            XCTAssertEqual(try store.upgradeConfig(permit), before)
            XCTAssertThrowsError(try store.commitUpgrade(permit, target: target))
            let other = AccountTxn.BrowserUpdate(source: source == first ? previous : first, target: latest)
            XCTAssertThrowsError(try store.commitUpgrade(permit, plan: .browser(other)))
            try store.commitUpgrade(permit, plan: plan)
            XCTAssertThrowsError(try store.commitUpgrade(permit, plan: plan))
            let fresh = relaunch(store)
            var expected = before
            expected.generation += 1
            expected.browserVersion = latest
            XCTAssertEqual(try fresh.load(id), expected)
            XCTAssertEqual(expected.effectiveBaseDiskID, source == first ? nil : target)
            expected.browserVersion = nil
            XCTAssertThrowsError(try fresh.save(expected))
            let retry = try XCTUnwrap(fresh.reserve(.desktopApps, for: id))
            XCTAssertThrowsError(try fresh.beginUpgrade(retry, plan: plan))
            XCTAssertFalse(fresh.transactionPending(id))
            fresh.release(retry)
            XCTAssertNil(try fresh.reset(id).browserVersion)
        }
    }

    func testBrowserRequiresExactPairAndMatchingKnownSource() throws {
        let store = try fixture()
        let owner = try XCTUnwrap(store.reserve(.desktopApps, for: id))
        for (source, destination) in [(latest, latest), (newer, latest), (first, previous), (previous, newer),
                                      ("156.0.8078.149-2~deb13u1", latest), ("", latest)] {
            let plan = AccountTxn.UpgradePlan.browser(.init(source: source, target: destination))
            XCTAssertThrowsError(try store.beginUpgrade(owner, plan: plan))
            XCTAssertFalse(store.transactionPending(id))
        }
        var config = try store.load(id)
        let plan = AccountTxn.UpgradePlan.browser(.init(source: previous, target: latest))
        for hint in [newer, first] {
            config.browserVersion = hint
            try store.writeSnapshot(config)
            XCTAssertThrowsError(try store.beginUpgrade(owner, plan: plan))
            XCTAssertFalse(store.transactionPending(id))
        }
        config.browserVersion = previous
        config.generation = .max
        try store.writeSnapshot(config)
        XCTAssertThrowsError(try store.beginUpgrade(owner, plan: plan))
        XCTAssertFalse(store.transactionPending(id))
        config.generation = 9
        try store.writeSnapshot(config)
        try store.beginUpgrade(owner, plan: plan)
        try store.commitUpgrade(owner, plan: plan)
        XCTAssertEqual(try relaunch(store).load(id).generation, 10)
    }

    func testBrowserRejectsInconsistentJournalsBeforeWritingOrSwapping() throws {
        let store = try fixture()
        let owner = try XCTUnwrap(store.reserve(.desktopApps, for: id))
        let plan = AccountTxn.UpgradePlan.browser(.init(source: previous, target: latest))
        let directory = try store.beginUpgrade(owner, plan: plan)
        let journal = directory.appendingPathComponent("op.json")
        let disk = try DesktopDiskIdentity(disk: store.paths.disk(id))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        let record = try store.journal(id)
        var forged = try store.snapshot(record.target, id: id)
        forged.effectiveBaseDiskID = target
        let changes: [[String: Any]] = [
            ["version": 3], ["version": 1], ["browser": NSNull()], ["kind": "reset"], ["phase": "preparing"],
            ["browser": ["source": newer, "target": latest]], ["target": try forged.encoded().base64EncodedString()]
        ]
        for change in changes {
            let data = try JSONSerialization.data(withJSONObject: fields.merging(change) { _, new in new })
            try data.write(to: journal)
            XCTAssertThrowsError(try store.upgradeConfig(owner))
            XCTAssertThrowsError(try store.commitUpgrade(owner, plan: plan))
            XCTAssertThrowsError(try relaunch(store).load(id))
            XCTAssertEqual(try DesktopDiskIdentity(disk: store.paths.disk(id)), disk)
            XCTAssertEqual(try Data(contentsOf: journal), data)
        }
    }

    func testBrowserRechecksConfigMediaAndRegistrationBeforeCommit() throws {
        for changed in ["config", "disk", "backup", "registration"] {
            let store = try fixture(), paths = store.paths
            var config = try store.load(id)
            let owner = try XCTUnwrap(store.reserve(.desktopApps, for: id))
            let plan = AccountTxn.UpgradePlan.browser(.init(source: previous, target: latest))
            let directory = try store.beginUpgrade(owner, plan: plan)
            _ = try store.upgradeConfig(owner)
            switch changed {
            case "config":
                config.displayName = "改名"
                try store.writeSnapshot(config)
            case "registration": try DesktopAppRegistration.recordFreshClone(in: paths.accountDir(id))
            default:
                let file = changed == "disk" ? paths.disk(id) : directory.appendingPathComponent("backup.raw")
                try FileOps.writeAtomically(original, to: file)
            }
            XCTAssertThrowsError(try store.upgradeConfig(owner), changed)
            XCTAssertThrowsError(try store.commitUpgrade(owner, plan: plan), changed)
            XCTAssertThrowsError(try relaunch(store).load(id), changed)
            XCTAssertEqual(try store.readConfig(id), config, changed)
        }
    }

    func testV1RecoveryAfterDowngradeAllowsOnlyAnOmittedBrowserHint() throws {
        for mismatch in ["none", "name", "knownVersion"] {
            let store = try fixture()
            var live = try store.load(id)
            if mismatch == "knownVersion" {
                live.browserVersion = previous
                try store.writeSnapshot(live)
            }
            _ = try begin(store)
            // v0.1.52 omits the new field when journaling but leaves config.json intact.
            live.browserVersion = latest
            if mismatch == "name" { live.displayName = "改名" }
            try store.writeSnapshot(live)
            let reopened = relaunch(store)
            if mismatch == "none" {
                XCTAssertEqual(try reopened.load(id), live)
                XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), original)
            } else {
                XCTAssertThrowsError(try reopened.load(id))
                XCTAssertNotEqual(try Data(contentsOf: store.paths.disk(id)), original)
            }
        }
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

    func testFullMaintenanceRequiresOriginalPackageTable() throws {
        let manifest = try bundledRuntimeManifest()
        let store = try fixture()
        let upgrade = AccountUpgrade(manifest: manifest, paths: store.paths, id: id)
        let dir = store.paths.root
        let path = dir.appendingPathComponent("legacy-runtime.json")
        XCTAssertThrowsError(try upgrade.maintenanceManifest(resources: dir, browserOnly: false))
        XCTAssertEqual(try upgrade.maintenanceManifest(resources: dir, browserOnly: true), manifest)
        try Data("{}".utf8).write(to: path)
        XCTAssertThrowsError(try upgrade.maintenanceManifest(resources: dir, browserOnly: false))
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources")
        let legacy = try upgrade.maintenanceManifest(resources: resources, browserOnly: false)
        XCTAssertEqual(legacy.diskID, AccountUpgrade.legacyDiskID)
        XCTAssertEqual(legacy.debPackages.count, 232)
        XCTAssertEqual(legacy.debPackages.first { $0.name == "dbus-user-session" }?.version, "1.16.2-2")
        XCTAssertEqual(AccountUpgrade.packages(in: legacy), upgrade.packages)
    }

    func testLegacyMappingRequiresApprovedRecipeAndBrowserPair() throws {
        let config = try fixture().load(id)
        let bytes = try JSONEncoder().encode(bundledRuntimeManifest())
        let source = String(decoding: bytes, as: UTF8.self)
        for (original, replacement) in [(AccountUpgrade.december26DiskID, target), (latest, previous)] {
            let changed = source.replacingOccurrences(of: original, with: replacement)
            XCTAssertNotEqual(changed, source)
            let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(changed.utf8))
            XCTAssertNil(AccountUpgrade.systemTarget(for: config, manifest: manifest))
        }
    }

    @MainActor
    func testFreshResetAndConcurrentDesktopTargets() throws {
        let manifest = try bundledRuntimeManifest()
        let store = try fixture()
        let old = try runtime(store)
        XCTAssertEqual(old.systemUpgradeTarget, AccountUpgrade.legacyDiskID)
        let hash = DesktopAppRules.digest(original)
        try BaseManifest(version: manifest.manifestVersion, diskID: manifest.diskID, diskSHA256: hash,
                         diskSize: UInt64(original.count), efiSHA256: hash).encoded().write(to: store.paths.baseManifest)
        let freshID = try XCTUnwrap(AccountID("fresh"))
        let config = try store.create(id: freshID, displayName: "新建", network: .offline, node: nil, secret: nil, probe: nil)
        let fresh = AccountRuntime(config: config, store: store)
        fresh.upgradeManifest = { manifest }
        XCTAssertNil(fresh.systemUpgradeTarget)
        XCTAssertEqual(config.desktopDiskID, manifest.diskID)
        let catalog = store.desktopCatalog
        catalog.attach(old)
        catalog.attach(fresh)
        XCTAssertEqual(catalog.retainedDiskIDs(), [try XCTUnwrap(old.config.baseDiskID), AccountUpgrade.legacyDiskID, manifest.diskID])
        let permit = try XCTUnwrap(store.reserve(.desktopApps, for: id))
        try store.beginUpgrade(permit, target: XCTUnwrap(old.systemUpgradeTarget))
        try store.commitUpgrade(permit, target: AccountUpgrade.legacyDiskID)
        old.config = try XCTUnwrap(store.recoverAccount(id, owner: permit))
        store.release(permit)
        XCTAssertNil(old.systemUpgradeTarget)
        XCTAssertEqual(old.config.desktopDiskID, AccountUpgrade.legacyDiskID)
        XCTAssertEqual(catalog.retainedDiskIDs(), [AccountUpgrade.legacyDiskID, manifest.diskID])
        _ = try store.reset(id)
        old.config = try store.load(id)
        XCTAssertNil(old.config.effectiveBaseDiskID)
        XCTAssertNil(old.systemUpgradeTarget)
        XCTAssertEqual(old.config.desktopDiskID, manifest.diskID)
        XCTAssertEqual(catalog.retainedDiskIDs(), [manifest.diskID])
    }

    func testInstalledPairRequiresTwoUnambiguousHealthyArm64Records() {
        func record(_ name: String, _ version: String) -> String {
            "Package: \(name)\nStatus: install ok installed\nArchitecture: arm64\nVersion: \(version)\n\n"
        }
        let a = record("chromium", previous), b = record("chromium-common", previous)
        func read(_ text: String) -> String? { AccountUpgrade.installedPair(Data(text.utf8)) }
        XCTAssertEqual(read(a + record("chromium-sandbox", latest) + b), previous)
        XCTAssertEqual(read(b + a), previous)
        for invalid in [a, b, a + b + a, a + record("chromium-common", latest),
                        a + b.replacingOccurrences(of: "arm64", with: "amd64"),
                        a + b.replacingOccurrences(of: "installed", with: "unpacked")] {
            XCTAssertNil(read(invalid))
        }
    }

    private func upgradedFixture() throws -> AccountStore {
        let store = try fixture()
        let owner = try begin(store)
        try store.commitUpgrade(owner, target: target)
        _ = try store.recoverAccount(id, owner: owner)
        store.release(owner)
        return store
    }

    @MainActor
    private func ordinaryBoot(_ rt: AccountRuntime, allowed: Bool = true) async {
        var boots = 0
        rt.onStartVMForTesting = { _, _, completion in
            boots += 1
            completion?(.success(()))
            return true
        }
        let done = expectation(description: "cold start")
        rt.start { result in
            if case .failure(let error) = result { XCTAssertFalse(allowed, "\(error)") }
            else { XCTAssertTrue(allowed) }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(boots, allowed ? 1 : 0)
    }

    @MainActor
    func testBrowserDeterministicSkipPersistsUntilTheConditionOrTargetChanges() throws {
        XCTAssertEqual(ProvisioningVM.systemTimeout, .seconds(600))
        XCTAssertLessThanOrEqual(ProvisioningVM.browserTimeout + ProvisioningVM.stopTimeout, .seconds(120))
        let store = try upgradedFixture(), rt = try runtime(store)
        let upgrade = AccountUpgrade(manifest: try XCTUnwrap(rt.upgradeManifest()), paths: store.paths, id: id)
        let pair = AccountTxn.BrowserUpdate(source: previous, target: latest)
        let old = Date().addingTimeInterval(-172800)
        XCTAssertTrue(try upgrade.browserAttempt(pair, record: true, now: old))
        let block = AccountUpgrade.Block(inode: 42, condition: Data([1]))
        XCTAssertTrue(try upgrade.browserAttempt(pair, record: true, now: old, block: block))
        XCTAssertFalse(try upgrade.browserAttempt(pair, record: false) { inode in
            XCTAssertEqual(inode, 42)
            return Data([1])
        })
        XCTAssertTrue(try upgrade.browserAttempt(.init(source: previous, target: newer), record: false))
        XCTAssertTrue(try upgrade.browserAttempt(pair, record: true) { _ in Data([2]) })
        XCTAssertFalse(try upgrade.browserAttempt(pair, record: false))
    }

    @MainActor
    func testBrowserBackoffExpiresAndDoesNotBlockANewTarget() throws {
        let store = try upgradedFixture(), rt = try runtime(store)
        let upgrade = AccountUpgrade(manifest: try XCTUnwrap(rt.upgradeManifest()), paths: store.paths, id: id)
        let pair = AccountTxn.BrowserUpdate(source: previous, target: latest)
        let now = Date()
        XCTAssertTrue(try upgrade.browserAttempt(pair, record: true, now: now))
        XCTAssertFalse(try upgrade.browserAttempt(pair, record: false, now: now.addingTimeInterval(86399)))
        XCTAssertTrue(try upgrade.browserAttempt(pair, record: false, now: now.addingTimeInterval(86400)))
        XCTAssertTrue(try upgrade.browserAttempt(.init(source: previous, target: newer), record: false, now: now))
    }

    @MainActor
    func testBrowserActualPairOverridesMissingStaleAndHigherHints() async throws {
        let store = try upgradedFixture()
        for actual in [latest, newer, "1.0", nil, latest, previous, latest] {
            let rt = try runtime(store)
            rt.readBrowserVersion = { _ in actual }
            rt.browserPackagesReady = { _ in
                XCTAssertEqual(actual, self.previous)
                return true
            }
            var runs = 0
            rt.runUpgradeForTesting = { _ in
                runs += 1
                XCTAssertEqual(actual, self.previous)
                return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
            }
            await ordinaryBoot(rt)
            XCTAssertNil(rt.browserUpdateNote)
            XCTAssertEqual(runs, actual == previous ? 1 : 0)
            let current = try store.load(id)
            XCTAssertEqual(current.browserVersion, actual == previous ? latest : actual)
            XCTAssertEqual(current.effectiveBaseDiskID, target)
        }
    }

    @MainActor
    func testBrowserMissRollsForwardOnNextColdBootAndFailureRestoresBeforeBoot() async throws {
        let store = try upgradedFixture()
        let disk = store.paths.disk(id)
        let clean = try Data(contentsOf: disk)
        var runs = 0, probes = 0
        for attempt in 1...4 {
            let rt = try runtime(store)
            rt.readBrowserVersion = { _ in self.previous }
            rt.browserPackagesReady = { _ in
                probes += 1
                XCTAssertFalse(store.transactionPending(self.id))
                if attempt == 2 { throw ComponentDownloader.Failure.insufficientDiskSpace(required: 2, available: 1) }
                return attempt > 1
            }
            rt.runUpgradeForTesting = { _ in
                XCTAssertTrue(store.transactionPending(self.id))
                runs += 1
                let handle = try FileHandle(forWritingTo: disk)
                try handle.write(contentsOf: Data("partial".utf8))
                try handle.close()
                throw ProvisioningError.timedOut
            }
            await ordinaryBoot(rt)
            XCTAssertEqual(try Data(contentsOf: disk), clean)
            XCTAssertFalse(store.transactionPending(id))
            XCTAssertNil(rt.systemUpgradeSkip)
            XCTAssertEqual(runs, attempt >= 3 ? 1 : 0)
            switch attempt {
            case 2:
                XCTAssertEqual(rt.browserUpdateNote, OverviewSpec.browserUpdateNote(.macSpace))
                // No installation attempt was recorded during package preparation.
                XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.accountDir(id)
                    .appendingPathComponent("browser-attempt.json").path))
            case 3: XCTAssertEqual(rt.browserUpdateNote, OverviewSpec.browserUpdateNote(.installation))
            default: XCTAssertNil(rt.browserUpdateNote) // A retry marker alone does not imply failure.
            }
        }
        XCTAssertEqual(probes, 3)
    }

    @MainActor
    func testBrowserSpaceNotesAfterAnAttemptRespectRetryInterval() async throws {
        for guest in [false, true] {
            let store = try upgradedFixture(), rt = try runtime(store)
            var runs = 0
            rt.readBrowserVersion = { _ in self.previous }
            rt.browserPackagesReady = { _ in true }
            rt.runUpgradeForTesting = { _ in
                runs += 1
                if guest { throw AccountUpgrade.Outcome.guestSpace(2) }
                throw ComponentDownloader.Failure.insufficientDiskSpace(required: 2, available: 1)
            }
            for _ in 1...2 {
                await ordinaryBoot(rt)
                XCTAssertEqual(runs, 1)
                let note = try XCTUnwrap(rt.browserUpdateNote)
                XCTAssertTrue(note.contains(guest ? "清理环境内" : "清理 Mac"))
                XCTAssertTrue(note.contains("24 小时"))
                XCTAssertTrue(note.contains("重启环境"))
            }
        }
    }

    @MainActor
    func testFullCommitReconcilesExistingBrowserHintAfterJournalRetirement() async throws {
        let store = try fixture()
        var config = try store.load(id)
        config.browserVersion = first
        try FileOps.writeAtomically(config.encoded(), to: store.paths.configFile(id), mode: 0o600)
        let rt = try runtime(store)
        rt.runUpgradeForTesting = { _ in
            .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
        }
        await ordinaryBoot(rt)
        XCTAssertFalse(store.transactionPending(id))
        XCTAssertEqual(try store.load(id).browserVersion, latest)
        XCTAssertEqual(try store.load(id).effectiveBaseDiskID, AccountUpgrade.legacyDiskID)
    }

    @MainActor
    func testBrowserModifiedSystemStillGetsIndependentUpdate() async throws {
        let store = try fixture(), rt = try runtime(store)
        var runs = 0
        rt.readBrowserVersion = { _ in self.first }
        rt.browserPackagesReady = { _ in true }
        rt.runUpgradeForTesting = { step in
            runs += 1
            if runs == 1 {
                step("path-1")
                return .init(sawCompletionMarker: false, scriptExitCode: 78, didShutDownCleanly: true)
            }
            return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
        }
        await ordinaryBoot(rt)
        XCTAssertEqual(runs, 2)
        XCTAssertEqual(rt.systemUpdateNote(remedy: nil), OverviewSpec.systemUpdateNote(.modified))
        XCTAssertNil(rt.browserUpdateNote)
        XCTAssertEqual(rt.systemUpgradeSkip, .modified)
        XCTAssertNil(try store.load(id).effectiveBaseDiskID)
        XCTAssertEqual(try store.load(id).browserVersion, latest)
    }

    @MainActor
    func testBrowserShutdownRestoresDiskAndConfigurationWithoutBooting() async throws {
        for hint in [nil, latest, previous] {
            try await cancelledMaintenance(hint: hint)
        }
    }

    @MainActor
    private func cancelledMaintenance(hint: String?) async throws {
        let store = try upgradedFixture()
        var initial = try store.load(id)
        initial.browserVersion = hint
        try store.writeSnapshot(initial)
        let rt = try runtime(store)
        let disk = store.paths.disk(id), original = try Data(contentsOf: disk)
        let config = try store.load(id)
        rt.readBrowserVersion = { _ in self.previous }
        rt.browserPackagesReady = { _ in
            XCTAssertTrue(rt.powerControl.switchBusy, "A double click must not cancel the initial probe")
            return true
        }
        let stopped = expectation(description: "cancelled and settled")
        rt.runUpgradeForTesting = { _ in
            let handle = try FileHandle(forWritingTo: disk)
            try handle.write(contentsOf: Data("partial".utf8))
            try handle.close()
            XCTAssertNil(rt.powerControl.toggleRefusal)
            XCTAssertFalse(rt.powerControl.switchBusy)
            XCTAssertNotNil(rt.powerControl.restartRefusal)
            if !rt.stop(completion: { stopped.fulfill() }) {
                XCTFail("ordinary shutdown refused")
                _ = rt.stop(force: true) { stopped.fulfill() }
            }
            try Task.checkCancellation()
            XCTFail("maintenance continued")
            throw ProvisioningError.timedOut
        }
        await ordinaryBoot(rt, allowed: false)
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertNil(rt.browserUpdateNote)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertNil(rt.operation)
        XCTAssertEqual(try store.load(id), config)
        XCTAssertEqual(try Data(contentsOf: disk), original)
        XCTAssertFalse(store.transactionPending(id))
        await ordinaryBoot(rt)
    }

    @MainActor
    func testBrowserUnconfirmedStopAndFailedRecoveryNeverBoot() async throws {
        final class Machine { var stopped = false }
        for claimed in [false, true] {
            let store = try upgradedFixture(), rt = try runtime(store)
            let machine = Machine()
            rt.readBrowserVersion = { _ in self.previous }
            rt.browserPackagesReady = { _ in true }
            rt.runUpgradeForTesting = { _ in
                if claimed {
                    MediaOccupancy.shared.hold(instance: ObjectIdentifier(machine), media: [store.paths.disk(self.id)],
                                               permit: rt.operation, retaining: [machine], isTerminal: { machine.stopped })
                } else {
                    try Data("unknown".utf8).write(to: store.paths.disk(self.id), options: .atomic)
                }
                throw ProvisioningError.timedOut
            }
            await ordinaryBoot(rt, allowed: false)
            XCTAssertNil(rt.browserUpdateNote)
            XCTAssertTrue(store.transactionPending(id))
            if claimed {
                XCTAssertTrue(rt.stopWedged)
                machine.stopped = true
                MediaOccupancy.shared.refresh()
                XCTAssertFalse(store.transactionPending(id))
            }
        }
    }

    @MainActor
    func testBrowserCacheMissThenReadyOnNextBoot() async throws {
        let store = try upgradedFixture()
        let clean = try Data(contentsOf: store.paths.disk(id))
        var runs = 0
        for ready in [false, true] {
            let rt = try runtime(store)
            rt.readBrowserVersion = { _ in self.first }
            rt.browserPackagesReady = { _ in ready }
            rt.runUpgradeForTesting = { _ in
                runs += 1
                return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
            }
            await ordinaryBoot(rt)
            XCTAssertNil(rt.browserUpdateNote)
            XCTAssertEqual(runs, ready ? 1 : 0)
            XCTAssertEqual(try store.load(id).browserVersion, ready ? latest : first)
            XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), clean)
            XCTAssertNil(rt.workspaceBannerError)
            XCTAssertEqual(FileManager.default.fileExists(atPath: store.paths.accountDir(id)
                .appendingPathComponent("browser-attempt.json").path), ready)
        }
    }

    @MainActor
    func testBrowserNoteRequiresVerifiedPairAndSurvivesOnlyItsOwnBackoff() async throws {
        for blocked in [true, false] {
            let store = try upgradedFixture(), rt = try runtime(store)
            var installed = previous, runs = 0
            rt.readBrowserVersion = { _ in installed }
            rt.browserPackagesReady = { _ in true }
            rt.runUpgradeForTesting = { _ in
                runs += 1
                return .init(sawCompletionMarker: false, scriptExitCode: blocked ? 78 : 1, didShutDownCleanly: true)
            }
            for _ in 1...2 {
                await ordinaryBoot(rt)
                XCTAssertEqual(runs, 1)
                XCTAssertEqual(rt.browserUpdateNote, OverviewSpec.browserUpdateNote(blocked ? .blocked : .installation))
                XCTAssertNil(rt.systemUpdateNote(remedy: nil))
                XCTAssertNil(rt.workspaceBannerError)
            }
            let manifest = rt.upgradeManifest
            rt.upgradeManifest = { nil }
            XCTAssertNil(rt.browserUpdateNote)
            rt.upgradeManifest = manifest
            installed = latest
            await ordinaryBoot(rt)
            XCTAssertNil(rt.browserUpdateNote)
            XCTAssertEqual(runs, 1)
        }
    }

    @MainActor
    func testSystemNoteClearsOnNextCheckAndDoesNotReplaceRecovery() async throws {
        let store = try fixture(), rt = try runtime(store)
        rt.prepareUpgradePackages = { _ in throw URLError(.notConnectedToInternet) }
        await ordinaryBoot(rt)
        XCTAssertEqual(rt.systemUpdateNote(remedy: nil), OverviewSpec.systemUpdateNote(.download))
        let manifest = rt.upgradeManifest
        rt.upgradeManifest = { nil }
        XCTAssertNil(rt.systemUpdateNote(remedy: nil))
        rt.upgradeManifest = manifest
        rt.prepareUpgradePackages = { _ in false }
        await ordinaryBoot(rt)
        XCTAssertNil(rt.systemUpdateNote(remedy: nil))
        rt.prepareUpgradePackages = { _ in throw URLError(.cancelled) }
        await ordinaryBoot(rt, allowed: false)
        XCTAssertNil(rt.systemUpdateNote(remedy: nil))
        try FileOps.writeAtomically(Data("pending".utf8), to: store.restorePendingFile(id), mode: 0o600)
        rt.refreshRestoreMarkers()
        XCTAssertFalse(rt.beginUpgradeIfReady(registration: .unreadable, displayPixels: nil, bootLabel: nil,
                                              bootPurpose: .standard, completion: nil))
        XCTAssertTrue(rt.showsRestorePendingNote)
        XCTAssertNil(rt.systemUpdateNote(remedy: nil))
    }

    @MainActor
    func testRegistrationMaintenanceMatrix() async throws {
        for system in [true, false] {
            for sample in MaintenanceRegistrationSample.allCases {
                try await withOverviewRowFixture(
                    accountBaseVersion: system ? "13.20261204.1" : "13.20261215.1",
                    accountBaseDiskID: system ? nil : target
                ) { f in
                    let rt = f.runtime, model = f.model, store = model.store
                    let file = rt.paths.accountDesktopAppsFile(id), disk = rt.paths.disk(id)
                    try sample.prepare(rt)
                    let bytes = try? Data(contentsOf: file)
                    let digest = SHA256.hash(data: try Data(contentsOf: disk))
                    let before = try store.load(id)
                    XCTAssertNil(rt.systemUpdateNote(remedy: nil))
                    XCTAssertNil(rt.browserUpdateNote)
                    XCTAssertEqual(rt.systemUpgradeTarget != nil, system)
                    XCTAssertEqual(rt.desktopApps.presentation.grant != nil, sample.canRequestGrant)
                    let source = system ? first : previous
                    var actual = source, reads = 0, preparations = 0, runs = 0
                    rt.hostMemoryPressure = { .normal }
                    rt.prepareUpgradePackages = { _ in
                        XCTAssertTrue(system)
                        preparations += 1
                        return true
                    }
                    rt.readBrowserVersion = { _ in reads += 1; return actual }
                    rt.browserPackagesReady = { _ in
                        XCTAssertFalse(system)
                        preparations += 1
                        return true
                    }
                    rt.runUpgradeForTesting = { _ in
                        XCTAssertTrue(store.transactionPending(self.id))
                        XCTAssertEqual(try store.journal(self.id).browser != nil, !system)
                        runs += 1
                        actual = self.latest
                        return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
                    }
                    for boot in 1...(sample.canRequestGrant ? 3 : 2) {
                        if boot == 3 {
                            // Only simulate the existing, explicitly confirmed, stopped-account grant.
                            try rt.authorizeDesktop(XCTUnwrap(rt.desktopApps.presentation.grant))
                            XCTAssertNil(rt.systemUpdateNote(remedy: nil))
                        }
                        await ordinaryBoot(rt)
                        let admitted = sample.admitsMaintenance || boot == 3
                        let current = try store.load(id)
                        let row = model.desktopRowVisible(for: rt) ? model.desktopRow(for: rt)?.spec : nil
                        let context = "sample=\(sample) system=\(system) boot=\(boot)"
                        let expected: String?
                        if !system || admitted {
                            expected = nil
                        } else {
                            switch sample {
                            case .movedInstalled: expected = OverviewSpec.systemUpdateNote(.diskMismatch, canGrant: true)
                            case .movedEmpty, .replaced, .movedPending: expected = OverviewSpec.systemUpdateNote(.diskMismatch)
                            case .corrupt: expected = OverviewSpec.systemUpdateNote(.unreadable)
                            case .pending: expected = OverviewSpec.systemUpdateNote(.pending)
                            default: return XCTFail(context)
                            }
                        }
                        XCTAssertEqual(rt.systemUpdateNote(remedy: row?.remedy), expected, context)
                        XCTAssertNil(rt.browserUpdateNote, context)
                        // Project a running account as well. The boot hook never starts a real VM.
                        rt.vmState = .running
                        let running = model.desktopRowVisible(for: rt) ? model.desktopRow(for: rt)?.spec : nil
                        XCTAssertNil(rt.workspaceBannerError)
                        XCTAssertEqual(rt.systemUpdateNote(remedy: running?.remedy), expected, context)
                        XCTAssertNil(rt.browserUpdateNote, context)
                        if sample == .movedEmpty && !admitted {
                            XCTAssertNil(running)
                            if system {
                                let note = try XCTUnwrap(rt.systemUpdateNote(remedy: nil))
                                XCTAssertTrue(note.contains("关机后导出备份，再恢复到新环境"))
                                XCTAssertTrue(note.contains("仅含配置、Claude Code 和浏览器资料"))
                            }
                        }
                        rt.vmState = .stopped
                        if !admitted { XCTAssertEqual(reads, 0, context) }
                        XCTAssertEqual(preparations, admitted ? 1 : 0)
                        XCTAssertEqual(runs, admitted ? 1 : 0)
                        XCTAssertEqual(actual, admitted ? latest : source)
                        XCTAssertFalse(store.transactionPending(id))
                        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: disk)), digest)
                        XCTAssertNil(rt.workspaceBannerError)
                        XCTAssertNil(rt.upgradeRetryLock)
                        XCTAssertNil(model.dialog)
                        if admitted {
                            XCTAssertEqual(current.effectiveBaseDiskID, system ? AccountUpgrade.legacyDiskID : nil)
                            XCTAssertEqual(current.baseDiskID, before.baseDiskID)
                            if !system { XCTAssertEqual(current.browserVersion, latest) }
                            if sample != .absent {
                                XCTAssertEqual(getxattr(file.path, "com.cchouse.disk-volume-uuid", nil, 0, 0, 0), 36)
                            }
                        } else {
                            XCTAssertEqual(current, before)
                            XCTAssertEqual(try Data(contentsOf: file), bytes)
                            if sample.canRequestGrant {
                                let count = getxattr(file.path, "com.cchouse.disk-volume-uuid", nil, 0, 0, 0)
                                let code = errno
                                XCTAssertEqual(count, -1)
                                XCTAssertEqual(code, ENOATTR)
                            }
                            XCTAssertFalse(FileManager.default.fileExists(atPath: rt.paths.accountDir(id)
                                .appendingPathComponent("browser-attempt.json").path))
                            switch sample {
                            case .movedEmpty:
                                XCTAssertNil(row)
                                XCTAssertNil(model.spaceNote(for: rt))
                                XCTAssertFalse(rt.showsRestorePendingNote)
                                XCTAssertNil(model.toast)
                            case .movedInstalled: XCTAssertEqual(row?.remedy, .grantDesktop)
                            case .replaced, .movedPending: XCTAssertEqual(row?.remedy, .exportBackup)
                            case .corrupt: XCTAssertEqual(row?.text, "应用状态无法读取")
                            case .pending: XCTAssertNotNil(row)
                            default: XCTFail("unexpected block")
                            }
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func testRegistrationStaleBrowserHints() async throws {
        for (hint, actual) in [(nil, previous), (nil, latest), (latest, previous), (previous, latest)] {
            let store = try upgradedFixture()
            var config = try store.load(id)
            config.browserVersion = hint
            try FileOps.writeAtomically(config.encoded(), to: store.paths.configFile(id), mode: 0o600)
            let file = store.paths.accountDesktopAppsFile(id)
            let record = try XCTUnwrap(DesktopAppRegistration.read(in: store.paths.accountDir(id)))
            try record.writeRenumberedLegacy(to: file)
            let rt = try runtime(store)
            XCTAssertNil(rt.systemUpgradeTarget)
            XCTAssertNotNil(rt.desktopApps.presentation.grant)
            var reads = 0
            rt.readBrowserVersion = { _ in reads += 1; return actual }
            rt.browserPackagesReady = { _ in XCTFail("registration blocked"); return true }
            await ordinaryBoot(rt)
            XCTAssertEqual(reads, 0)
            XCTAssertNil(rt.systemUpdateNote(remedy: nil))
            XCTAssertNil(rt.browserUpdateNote)
            XCTAssertNil(rt.workspaceBannerError)
            XCTAssertEqual(try store.load(id), config)
        }
    }

    @MainActor
    func testMismatchedRegistrationSkipsUpgradeWithoutLockingOrFailingBoot() async throws {
        let store = try fixture(), rt = try runtime(store)
        try Data("replacement".utf8).write(to: store.paths.disk(id), options: .atomic)
        let done = expectation(description: "ordinary boot")
        var prepared = false
        rt.prepareUpgradePackages = { _ in prepared = true; return true }
        rt.onStartVMForTesting = { _, purpose, completion in
            XCTAssertEqual(purpose, .standard)
            completion?(.success(()))
            return true
        }
        rt.start { result in
            if case .failure = result { XCTFail("Desktop mismatch must not prevent boot") }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertFalse(prepared)
        XCTAssertNil(rt.upgradeRetryLock)
        XCTAssertFalse(store.transactionPending(id))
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
        XCTAssertEqual(results, Array(repeating: "该环境尚未绑定网络，请先点击「绑定网络」", count: 2))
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
    func testLegacyOrdinaryBootSurvivesUnavailableUpgradePackages() async throws {
        var failures: [Error] = [
            ComponentDownloader.Failure.invalidCacheEntry,
            POSIXError(.ENOSPC),
            URLError(.notConnectedToInternet),
            URLError(.networkConnectionLost),
            ComponentDownloader.Failure.sourcesExhausted([
                .init(host: "deb.debian.org", statusOrReason: "离线", category: .transientNetwork)
            ]),
            ComponentDownloader.Failure.insufficientDiskSpace(required: 2, available: 1)
        ]
        for reason in ["HTTP 403", "HTTP 404", "SHA-256 校验失败", "重定向未通过安全检查"] {
            let sources = ["deb.debian.org", "snapshot.debian.org"].map {
                ComponentDownloader.SourceFailure(host: $0, statusOrReason: reason)
            }
            failures.append(ComponentDownloader.Failure.sourcesExhausted(sources))
        }
        for failure in failures {
            let store = try fixture(), rt = try runtime(store)
            rt.prepareUpgradePackages = { _ in throw failure }
            rt.runUpgradeForTesting = { _ in
                XCTFail("Missing components must never enter maintenance")
                throw ProvisioningError.invalidComponents
            }
            await ordinaryBoot(rt)
            let reason: AccountRuntime.SystemUpdateIssue
            switch failure {
            case ComponentDownloader.Failure.invalidCacheEntry: reason = .preparation
            case is POSIXError, ComponentDownloader.Failure.insufficientDiskSpace: reason = .macSpace
            default: reason = .download
            }
            XCTAssertEqual(rt.systemUpdateNote(remedy: nil), OverviewSpec.systemUpdateNote(reason))
            XCTAssertNil(rt.browserUpdateNote)
            XCTAssertTrue(rt.canAutoUpgradeSystem)
            XCTAssertFalse(store.transactionPending(id))
            XCTAssertNil(try store.load(id).effectiveBaseDiskID)
            XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), original)
        }
    }

    @MainActor
    func testLegacyBootDoesNotIgnoreCancellationOrRequiredDesktopUpgrade() async throws {
        let failures: [(VMBootPurpose, Error)] = [
            (.standard, URLError(.cancelled)),
            (.standard, CancellationError()),
            (.desktopApp, URLError(.networkConnectionLost))
        ]
        for (purpose, failure) in failures {
            let store = try fixture(), rt = try runtime(store)
            rt.prepareUpgradePackages = { _ in throw failure }
            rt.onStartVMForTesting = { _, _, completion in
                XCTFail("Unexpected ordinary boot")
                completion?(.success(()))
                return true
            }
            let done = expectation(description: "upgrade failure")
            rt.start(bootPurpose: purpose) { result in
                if case .success = result { XCTFail("Upgrade should have failed") }
                done.fulfill()
            }
            await fulfillment(of: [done], timeout: 5)
            XCTAssertFalse(store.transactionPending(id))
            XCTAssertNil(try store.load(id).effectiveBaseDiskID)
        }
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
                    XCTAssertEqual(String(describing: error), "该环境尚未绑定网络，请先点击「绑定网络」", testCase.name)
                } else {
                    XCTFail("pending binding admitted for \(testCase.name)")
                }
                secondDone.fulfill()
            }
            await fulfillment(of: [secondDone], timeout: 5)
            XCTAssertEqual(prepareCalls, 2, testCase.name)
            XCTAssertEqual(upgradeRuns, 1, testCase.name)
            XCTAssertNil(rt.systemUpgradeSkip, testCase.name)
            XCTAssertEqual(try store.load(id).effectiveBaseDiskID, AccountUpgrade.legacyDiskID, testCase.name)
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
                XCTAssertEqual(String(describing: error), "该环境尚未绑定网络，请先点击「绑定网络」")
            } else {
                XCTFail("pending binding admitted")
            }
            secondDone.fulfill()
        }
        await fulfillment(of: [secondDone], timeout: 5)
        XCTAssertEqual(prepareCalls, 2)
        XCTAssertEqual(upgradeRuns, 1)
        XCTAssertNil(rt.systemUpgradeSkip)
        XCTAssertEqual(try store.load(id).effectiveBaseDiskID, AccountUpgrade.legacyDiskID)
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
                XCTAssertEqual(String(describing: error), "环境磁盘空间不足，还需 1 GB")
            } else {
                XCTFail("expected guest space error")
            }
            firstDone.fulfill()
        }
        await fulfillment(of: [firstDone], timeout: 5)
        XCTAssertEqual(rt.systemUpdateNote(remedy: nil), OverviewSpec.systemUpdateNote(.guestSpace))
        XCTAssertEqual(rt.lastError, "环境磁盘空间不足，还需 1 GB")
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
        XCTAssertEqual(try store.load(id).effectiveBaseDiskID, AccountUpgrade.legacyDiskID)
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
                    XCTAssertEqual(String(describing: error), "该环境尚未绑定网络，请先点击「绑定网络」")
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
            XCTAssertEqual(secondError, "该环境尚未绑定网络，请先点击「绑定网络」")
            XCTAssertEqual(prepareCalls, 1)
            XCTAssertEqual(upgradeRuns, 1)
            XCTAssertEqual(rt.systemUpgradeSkip, .modified)

            // Resetting the account clears systemUpgradeSkip.
            let permit = try XCTUnwrap(rt.beginOperation(.reset))
            defer { rt.finishOperation(permit) }
            try await rt.resetDisks(owner: permit)
            XCTAssertNil(rt.systemUpdateNote(remedy: nil))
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
                    XCTAssertEqual(String(describing: error), "此环境无法自动更新，已保留原状。请重新启动环境。", name)
                } else { XCTFail("expected failure for \(name)") }
                firstDone.fulfill()
            }
            await fulfillment(of: [firstDone], timeout: 5)
            XCTAssertEqual(rt.systemUpdateNote(remedy: nil), OverviewSpec.systemUpdateNote(.installation))
            XCTAssertEqual(rt.systemUpgradeSkip, .failed, name)
            XCTAssertEqual(prepareCalls, 1, name)

            // Subsequent start skips upgrade and goes directly to ordinary boot.
            var secondError: String?
            rt.start { if case .failure(let error) = $0 { secondError = String(describing: error) } }
            XCTAssertEqual(secondError, "该环境尚未绑定网络，请先点击「绑定网络」", name)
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
                    XCTAssertEqual(String(describing: error), "此环境无法自动更新，已保留原状。请重新启动环境。")
                } else { XCTFail("expected staleConfig failure") }
                firstDone.fulfill()
            }
            await fulfillment(of: [firstDone], timeout: 5)
            XCTAssertEqual(rt.systemUpgradeSkip, .failed)
            XCTAssertEqual(prepareCalls, 1)

            var secondError: String?
            rt.start { if case .failure(let error) = $0 { secondError = String(describing: error) } }
            XCTAssertEqual(secondError, "该环境尚未绑定网络，请先点击「绑定网络」")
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
            "环境磁盘空间不足，还需 2 GB"
        )
        XCTAssertEqual(
            AccountUpgrade.failureMessage(ProvisioningError.invalidComponents),
            "此环境无法自动更新，已保留原状。请重新启动环境。"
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
                    XCTAssertEqual(String(describing: error), "该环境尚未绑定网络，请先点击「绑定网络」")
                } else { XCTFail("pending binding admitted") }
                done.fulfill()
            }
            await fulfillment(of: [done], timeout: 5)
            XCTAssertEqual(downloads, attempt)
            XCTAssertNil(rt.systemUpdateNote(remedy: nil))
            XCTAssertEqual(runs, attempt - 1)
            XCTAssertNil(rt.systemUpgradeSkip)
            XCTAssertEqual(try store.load(id).effectiveBaseDiskID, attempt == 1 ? nil : AccountUpgrade.legacyDiskID)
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

    // MARK: - Overview Desktop Row Legacy & Upgrade States (Issue #359 PR-C)

    private struct OverviewRowFixture {
        let model: AppModel
        let runtime: AccountRuntime
        let root: URL
        let manifest: RuntimeManifest
        let targetDiskID: String

        @MainActor func dispose() async {
            model.baseSetup.stop()
            await model.baseSetup.waitUntilStopped()
            model.shutdownControl()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private final class HangingDownloader: ComponentDownloaderProtocol, @unchecked Sendable {
        func prepareSystemComponents(
            _ manifest: RuntimeManifest,
            progress: @escaping @Sendable (ComponentDownloadProgress) -> Void
        ) async throws -> PreparedSystemComponents {
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        func prepareUpgradePackages(_ upgrade: AccountUpgrade, allowDownload: Bool) async throws -> Bool { true }
        func prepareClaudeCode(
            _ manifest: RuntimeManifest,
            progress: @escaping @Sendable (ComponentDownloadProgress) -> Void
        ) async throws -> PreparedClaudeComponent {
            throw CancellationError()
        }
        func garbageCollect(retaining manifest: RuntimeManifest) async throws {}
    }

    private struct StubProvisioner: LocalProvisionerProtocol {
        func provision(
            _ components: PreparedSystemComponents,
            stagingDir: URL,
            guestBinDir: URL,
            progress: @escaping @Sendable (ProvisioningProgress) -> Void
        ) async throws -> ProvisioningResult {
            throw CancellationError()
        }
    }

    private struct StubGuestBin: GuestBinProviding {
        let dir: URL
        func prepareGuestBin() async throws -> URL { dir }
    }

    private func bundledRuntimeManifest() throws -> RuntimeManifest {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
        return try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: file))
    }

    @MainActor
    private func makeOverviewRowFixture(
        baseManifestVersion: String? = nil,
        installedBaseDiskID: String? = nil,
        accountBaseVersion: String? = "13.20261204.1",
        accountBaseDiskSHA256: String? = String(repeating: "d", count: 64),
        accountBaseDiskID: String? = nil,
        accountEffectiveBaseDiskID: String? = nil,
        network: NetworkMode = .hostDirect,
        pendingFixedNode: Bool = false,
        restorePending: Bool = false,
        revokeDesktopApp: Bool = false,
        downloader: (any ComponentDownloaderProtocol)? = nil,
        provisioner: (any LocalProvisionerProtocol)? = nil,
        freeBytes: (@Sendable (URL) throws -> UInt64)? = nil
    ) throws -> OverviewRowFixture {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-upg-row-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()

        let manifest = try bundledRuntimeManifest()
        let baseDiskID = installedBaseDiskID ?? manifest.diskID
        let baseVer = baseManifestVersion ?? manifest.manifestVersion
        let hash = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        try original.write(to: paths.baseDisk)
        try original.write(to: paths.baseEFI)
        try BaseManifest(version: baseVer, diskID: baseDiskID, diskSHA256: hash,
                         diskSize: UInt64(original.count), efiSHA256: hash).encoded().write(to: paths.baseManifest)

        let accountID = id
        try FileManager.default.createDirectory(at: paths.accountDir(accountID), withIntermediateDirectories: true)
        try original.write(to: paths.disk(accountID))
        var config = AccountConfig(
            id: accountID,
            displayName: "老账号",
            macAddress: "02:11:22:33:44:55",
            cpus: 2,
            memoryMiB: 3072,
            network: pendingFixedNode ? .fixedNode : network,
            proxy: pendingFixedNode ? .pendingBinding(for: accountID) : nil,
            createdAt: Date(),
            machineIdB64: "AAAA",
            baseVersion: accountBaseVersion,
            baseDiskSHA256: accountBaseDiskSHA256,
            baseDiskID: accountBaseDiskID
        )
        config.effectiveBaseDiskID = accountEffectiveBaseDiskID
        try FileOps.writeAtomically(config.encoded(), to: paths.configFile(accountID), mode: 0o600)
        if restorePending {
            try FileOps.writeAtomically(Data("pending\n".utf8), to: store.restorePendingFile(accountID), mode: 0o600)
        }

        // Only offer the variant matching the resulting disk, never a fallback.
        let targetDiskID = accountEffectiveBaseDiskID ??
            (accountBaseVersion == "13.20261204.1" && !restorePending ? AccountUpgrade.legacyDiskID : manifest.diskID)
        let key = Curve25519.Signing.PrivateKey()
        let appVersion = "1:2.0~rc1-1"
        let appEntry: [String: Any] = [
            "id": DesktopGuest.appID,
            "name": DesktopAppUX.name,
            "version": appVersion,
            "min_app_version": "0.0.0",
            "variants": [[
                "base_disk_id": targetDiskID,
                "architecture": "arm64",
                "manifest_sha256": String(repeating: "b", count: 64),
                "manifest_size": 256,
                "artifacts": [[
                    "sha256": String(repeating: "c", count: 64),
                    "size": 1024,
                    "url": "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/example.deb",
                ]],
            ]],
        ]
        let iso = ISO8601DateFormatter()
        let now = Date()
        let payload = try JSONSerialization.data(withJSONObject: [
            "format": "cchouse-desktop-app-index",
            "version": 1,
            "serial": 1,
            "issued_at": iso.string(from: now.addingTimeInterval(-60)),
            "expires_at": iso.string(from: now.addingTimeInterval(86_400)),
            "apps": [appEntry],
            "revoked": [],
        ], options: .sortedKeys)
        let sig = try key.signature(for: Data("cchouse-desktop-app-index-v1\0".utf8) + payload)
        let envelopeData = try JSONSerialization.data(withJSONObject: [
            "payload": DesktopAppRules.base64URL(payload),
            "signatures": [["key_id": DesktopAppRules.keyID(key.publicKey), "sig": DesktopAppRules.base64URL(sig)]],
        ])
        let artifactStore = DesktopArtifactStore(paths: paths, keys: [key.publicKey])
        let verified = try artifactStore.accept(envelopeData)
        if revokeDesktopApp {
            // Simulate a high-water index-state revocation causing desktopSelection(for:) to return nil
            // while the cached index still lists a variant for targetDiskID.
            let statePayload = try JSONSerialization.data(withJSONObject: [
                "version": 1,
                "serial": 2,
                "payload_sha256": DesktopAppRules.digest(payload),
                "issued_at": iso.string(from: now),
                "revoked": [["id": DesktopGuest.appID, "version": appVersion]],
            ], options: .sortedKeys)
            try FileOps.writeAtomically(statePayload, to: paths.appIndexStateFile, mode: 0o600)
        }

        let inputs = BaseSetup.Inputs(
            manifest: manifest,
            indexSize: 1024,
            downloader: downloader ?? HangingDownloader(),
            provisioner: provisioner ?? StubProvisioner(),
            guestBin: StubGuestBin(dir: paths.baseDir),
            freeBytes: freeBytes ?? { try ComponentDownloader.availableBytes(at: $0) }
        )
        _ = NSApplication.shared
        let model = try AppModel(paths: paths, secrets: MemorySecretStore(), baseSetupInputs: inputs)
        model.desktopHostVersion = { "0.1.29" }
        var cachedLibrary = DesktopAppLibrary()
        cachedLibrary.entries = [.init(app: verified.apps[0])]
        model.store.desktopCatalog.setIndexForTesting(verified, library: cachedLibrary)
        let rt = try XCTUnwrap(model.runtime(accountID))
        model.selectedID = rt.id
        return OverviewRowFixture(model: model, runtime: rt, root: root, manifest: manifest, targetDiskID: targetDiskID)
    }

    @MainActor
    private func simulateRunning(_ rt: AccountRuntime, cpus: Int = 2, memoryMiB: Int = 3072) {
        let vm = rt.beginStartAttempt(mode: rt.mode, bootLabel: nil,
                                      resources: VMResourcePlan(cpus: cpus, memoryMiB: memoryMiB),
                                      completion: nil)
        rt.desktopApps.beginVM(vm, disk: nil, registration: nil, share: nil, metadata: nil,
                               cpus: cpus, memoryMiB: UInt64(memoryMiB))
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
    }

    @MainActor
    private func withOverviewRowFixture(
        baseManifestVersion: String? = nil,
        installedBaseDiskID: String? = nil,
        accountBaseVersion: String? = "13.20261204.1",
        accountBaseDiskSHA256: String? = String(repeating: "d", count: 64),
        accountBaseDiskID: String? = nil,
        accountEffectiveBaseDiskID: String? = nil,
        network: NetworkMode = .hostDirect,
        pendingFixedNode: Bool = false,
        restorePending: Bool = false,
        revokeDesktopApp: Bool = false,
        downloader: (any ComponentDownloaderProtocol)? = nil,
        provisioner: (any LocalProvisionerProtocol)? = nil,
        freeBytes: (@Sendable (URL) throws -> UInt64)? = nil,
        body: (OverviewRowFixture) async throws -> Void
    ) async throws {
        let fixture = try makeOverviewRowFixture(
            baseManifestVersion: baseManifestVersion,
            installedBaseDiskID: installedBaseDiskID,
            accountBaseVersion: accountBaseVersion,
            accountBaseDiskSHA256: accountBaseDiskSHA256,
            accountBaseDiskID: accountBaseDiskID,
            accountEffectiveBaseDiskID: accountEffectiveBaseDiskID,
            network: network,
            pendingFixedNode: pendingFixedNode,
            restorePending: restorePending,
            revokeDesktopApp: revokeDesktopApp,
            downloader: downloader,
            provisioner: provisioner,
            freeBytes: freeBytes
        )
        do {
            try await body(fixture)
        } catch {
            await fixture.dispose()
            throw error
        }
        await fixture.dispose()
    }

    @MainActor
    func testBrowserPowerSwitchCancelsOnlyOptionalMaintenance() async throws {
        let manifest = try bundledRuntimeManifest()
        try await withOverviewRowFixture(accountEffectiveBaseDiskID: manifest.diskID) { fixture in
            let rt = fixture.runtime
            let owner = try XCTUnwrap(rt.beginOperation(.desktopApps))
            rt.vmState = .starting
            let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(5)) }
            rt.upgradeTask = task
            defer {
                task.cancel()
                rt.upgradeTask = nil
                rt.vmState = .stopped
                rt.finishOperation(owner)
            }
            fixture.model.powerSwitch(rt)
            XCTAssertFalse(task.isCancelled)
            rt.browserMaintenance = true
            fixture.model.powerSwitch(rt)
            XCTAssertTrue(task.isCancelled)
            XCTAssertEqual(rt.vmState, .stopping)
            XCTAssertTrue(rt.powerControl.switchBusy)
        }
    }

    @MainActor
    func testBrowserProbeRetainsOrdinaryDesktopStartupStatus() async throws {
        let manifest = try bundledRuntimeManifest()
        try await withOverviewRowFixture(accountEffectiveBaseDiskID: manifest.diskID) { fixture in
            let runtime = fixture.runtime
            runtime.vmState = .starting
            let ordinary = try XCTUnwrap(fixture.model.desktopRow(for: runtime)).spec.text
            let owner = try XCTUnwrap(runtime.beginOperation(.desktopApps))
            runtime.upgradeTask = Task {}
            defer {
                runtime.upgradeTask = nil
                runtime.vmState = .stopped
                runtime.finishOperation(owner)
            }
            let probing = try XCTUnwrap(fixture.model.desktopRow(for: runtime)).spec.text
            XCTAssertEqual(probing, ordinary)
            XCTAssertNotEqual(probing, "正在更新系统组件…")
        }
    }

    @MainActor
    func testOverviewRowState1BaseUpdatingInBackground() async throws {
        // Non-auto-upgradeable account while base is updating in background shows baseUpdating copy.
        let oldDiskID = String(repeating: "1", count: 64)
        try await withOverviewRowFixture(
            baseManifestVersion: "13.20261204.1",
            installedBaseDiskID: oldDiskID,
            accountBaseVersion: "13.20261101.1",
            accountBaseDiskSHA256: nil
        ) { f in
            // Even before startBackgroundIfNeeded starts, RuntimeFreshness.canAutoUpgrade is true.
            let stoppedRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(stoppedRow.spec.text, "所有环境关机后，系统组件会自动完成更新")
            XCTAssertNil(stoppedRow.spec.remedy)
            XCTAssertEqual(stoppedRow.spec.open, .disabled)

            // Actively downloading in background: stopped does not show a no-op 重试 button; running gets shutdown.
            f.model.baseSetup.startBackgroundIfNeeded()
            XCTAssertEqual(f.model.baseSetup.backgroundPhase, .downloading)
            XCTAssertEqual(f.model.desktopRow(for: f.runtime)?.spec.text, "所有环境关机后，系统组件会自动完成更新")
            XCTAssertNil(f.model.desktopRow(for: f.runtime)?.spec.remedy)

            self.simulateRunning(f.runtime, cpus: 4, memoryMiB: 6144)
            let runningRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(runningRow.spec.text, "所有环境关机后，系统组件会自动完成更新")
            XCTAssertEqual(runningRow.spec.remedy, .shutdown)
            XCTAssertEqual(runningRow.spec.open, .disabled)
        }
    }

    @MainActor
    func testOverviewRowState2StoppedAutoUpgradeable() async throws {
        try await withOverviewRowFixture { f in
            let row = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(row.spec.text, DesktopAppUX.upgradeInstallStopped)
            XCTAssertNil(row.spec.remedy)
            XCTAssertEqual(row.spec.open, .firstInstall)
            XCTAssertFalse(row.spec.red)
        }
    }

    @MainActor
    func testOverviewRowState3RunningAutoUpgradeable() async throws {
        try await withOverviewRowFixture { f in
            self.simulateRunning(f.runtime, cpus: 2, memoryMiB: 3072)
            let lightRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(lightRow.spec.text, DesktopAppUX.upgradeInstallRunning)
            XCTAssertNil(lightRow.spec.remedy)
            XCTAssertEqual(lightRow.spec.open, .firstInstall)
            XCTAssertFalse(lightRow.spec.red)

            // Heavy-configured running legacy account also gets one-click upgrade+install, not dead-end or generic restart.
            self.simulateRunning(f.runtime, cpus: 4, memoryMiB: 6144)
            let heavyRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(heavyRow.spec.text, DesktopAppUX.upgradeInstallRunning)
            XCTAssertNil(heavyRow.spec.remedy)
            XCTAssertEqual(heavyRow.spec.open, .firstInstall)
        }
    }

    @MainActor
    func testOverviewRowState4SkippedModified() async throws {
        try await withOverviewRowFixture { f in
            f.runtime.prepareUpgradePackages = { _ in true }
            f.runtime.runUpgradeForTesting = { step in
                step("paths")
                step("path-29")
                return .init(sawCompletionMarker: false, scriptExitCode: 78, didShutDownCleanly: true)
            }
            let done = self.expectation(description: "exit 78 sets systemUpgradeSkip.modified")
            f.runtime.start { _ in done.fulfill() }
            await self.fulfillment(of: [done], timeout: 5)
            XCTAssertEqual(f.runtime.systemUpgradeSkip, .modified)
            XCTAssertEqual(f.runtime.upgradeModifiedPaths, ["/home/claude/.bash_profile"])

            let stoppedRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(stoppedRow.spec.text, "环境内系统文件被改过，已跳过自动更新")
            XCTAssertEqual(stoppedRow.spec.note, DesktopAppUX.upgradeSkippedModifiedNote(paths: ["/home/claude/.bash_profile"]))
            XCTAssertEqual(stoppedRow.spec.remedy, .retryUpgrade)
            XCTAssertEqual(stoppedRow.spec.secondaryRemedy, .openBrowser)
            XCTAssertEqual(stoppedRow.spec.open, .disabled)

            self.simulateRunning(f.runtime, cpus: 4, memoryMiB: 6144)
            let runningRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(runningRow.spec.text, "环境内系统文件被改过，已跳过自动更新")
            XCTAssertEqual(runningRow.spec.remedy, .retryUpgrade)
            XCTAssertEqual(runningRow.spec.secondaryRemedy, .openBrowser)
        }
    }

    @MainActor
    func testOverviewRowState5FailedAndTrulyLegacy() async throws {
        // 5a: systemUpgradeSkip == .failed
        try await withOverviewRowFixture { failedFixture in
            failedFixture.runtime.prepareUpgradePackages = { _ in true }
            failedFixture.runtime.runUpgradeForTesting = { _ in
                .init(sawCompletionMarker: false, scriptExitCode: 1, didShutDownCleanly: true)
            }
            let done = self.expectation(description: "failed upgrade sets systemUpgradeSkip.failed")
            failedFixture.runtime.start { _ in done.fulfill() }
            await self.fulfillment(of: [done], timeout: 5)
            XCTAssertEqual(failedFixture.runtime.systemUpgradeSkip, .failed)

            let failedRow = try XCTUnwrap(failedFixture.model.desktopRow(for: failedFixture.runtime))
            XCTAssertEqual(failedRow.spec.text, "自动更新未完成，暂无法安装")
            XCTAssertTrue(failedRow.spec.red)
            XCTAssertEqual(failedRow.spec.remedy, .retryUpgrade)
            XCTAssertEqual(failedRow.spec.secondaryRemedy, .revealUpgradeLog)
            XCTAssertEqual(failedRow.spec.open, .disabled)

            self.simulateRunning(failedFixture.runtime, cpus: 4, memoryMiB: 6144)
            let failedRunningRow = try XCTUnwrap(failedFixture.model.desktopRow(for: failedFixture.runtime))
            XCTAssertEqual(failedRunningRow.spec.text, "自动更新未完成，暂无法安装")
            XCTAssertTrue(failedRunningRow.spec.red)
            XCTAssertEqual(failedRunningRow.spec.remedy, .retryUpgrade)
            XCTAssertEqual(failedRunningRow.spec.secondaryRemedy, .revealUpgradeLog)
        }

        // 5b: truly un-upgradeable old account (very old baseVersion) offers export backup migration path.
        try await withOverviewRowFixture(accountBaseVersion: "13.20261101.1", accountBaseDiskSHA256: nil) { ancientFixture in
            let ancientStopped = try XCTUnwrap(ancientFixture.model.desktopRow(for: ancientFixture.runtime))
            XCTAssertEqual(ancientStopped.spec.text, "这个环境建得较早，暂时装不了")
            XCTAssertEqual(ancientStopped.spec.note, DesktopAppUX.legacyNote)
            XCTAssertEqual(ancientStopped.spec.remedy, .exportBackup)

            self.simulateRunning(ancientFixture.runtime, cpus: 4, memoryMiB: 6144)
            let ancientRunning = try XCTUnwrap(ancientFixture.model.desktopRow(for: ancientFixture.runtime))
            XCTAssertEqual(ancientRunning.spec.text, "这个环境建得较早，暂时装不了")
            XCTAssertEqual(ancientRunning.spec.note, DesktopAppUX.legacyNote)
            XCTAssertEqual(ancientRunning.spec.remedy, .exportBackup)
        }

        // Restore-pending old account cannot auto-upgrade either.
        try await withOverviewRowFixture(restorePending: true) { restoreFixture in
            let restoreRow = try XCTUnwrap(restoreFixture.model.desktopRow(for: restoreFixture.runtime))
            XCTAssertEqual(restoreRow.spec.text, "这个环境建得较早，暂时装不了")
            XCTAssertEqual(restoreRow.spec.note, DesktopAppUX.legacyNote)
            XCTAssertEqual(restoreRow.spec.remedy, .exportBackup)
        }
    }

    @MainActor
    func testUpgradedAccountWithNilBaseDiskIDNeverShowsLegacyWhenSelectionIsNil() async throws {
        // F4: upgraded account has baseDiskID == nil, effectiveBaseDiskID == baseInfo.diskID.
        // When selection == nil (e.g. app version is revoked), it must NOT show "这个环境建得较早，暂时装不了".
        let manifest = try bundledRuntimeManifest()
        try await withOverviewRowFixture(
            accountBaseVersion: "13.20261204.1",
            accountBaseDiskSHA256: String(repeating: "d", count: 64),
            accountBaseDiskID: nil,
            accountEffectiveBaseDiskID: manifest.diskID,
            revokeDesktopApp: true
        ) { f in
            XCTAssertNil(f.runtime.config.baseDiskID)
            XCTAssertEqual(f.runtime.config.desktopDiskID, manifest.diskID)
            let row = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertNotEqual(row.spec.text, DesktopAppUX.legacy)
            XCTAssertEqual(row.spec.text, DesktopAppUX.unsupported)
        }
    }

    func testBaseMissingErrorRemovesObsoletePreferencesReference() {
        let message = AccountStore.StoreError.baseMissing.description
        XCTAssertEqual(message, "未找到系统组件，请先在 cchouse 中完成首次准备")
        XCTAssertFalse(message.contains("偏好设置"))
    }

    // MARK: - Issue #385: Decouple account upgrade from base provisioning & honest background failure states

    private final class ScriptedDownloader: ComponentDownloaderProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var systemError: Error?
        var upgradePrepareCalls = 0

        init(systemError: Error? = nil) { self.systemError = systemError }

        func setSystemError(_ error: Error?) {
            lock.withLock { systemError = error }
        }

        func prepareSystemComponents(
            _ manifest: RuntimeManifest,
            progress: @escaping @Sendable (ComponentDownloadProgress) -> Void
        ) async throws -> PreparedSystemComponents {
            if let error = lock.withLock({ systemError }) { throw error }
            let placeholder = URL(fileURLWithPath: "/tmp")
            return .init(debianImage: placeholder, packagesIndex: placeholder, debPackages: [:])
        }

        func prepareUpgradePackages(_ upgrade: AccountUpgrade, allowDownload: Bool) async throws -> Bool {
            lock.withLock { upgradePrepareCalls += 1 }
            return allowDownload
        }

        func prepareClaudeCode(
            _ manifest: RuntimeManifest,
            progress: @escaping @Sendable (ComponentDownloadProgress) -> Void
        ) async throws -> PreparedClaudeComponent {
            throw CancellationError()
        }

        func garbageCollect(retaining manifest: RuntimeManifest) async throws {}
    }

    @MainActor
    func testAccountUpgradeDecoupledFromInstalledBaseDiskID() async throws {
        // Real-world scenario: installed base is still older 13.20261204.1 (diskID != bundled 13.20261213.1),
        // yet the existing 13.20261204.1 account must be eligible and able to upgrade immediately without
        // waiting for base image provisioning.
        let oldDiskID = "21ca8e" + String(repeating: "0", count: 58)
        let downloader = ScriptedDownloader(systemError: ComponentDownloader.Failure.invalidCacheEntry)
        try await withOverviewRowFixture(
            baseManifestVersion: "13.20261204.1",
            installedBaseDiskID: oldDiskID,
            downloader: downloader
        ) { f in
            XCTAssertNotEqual(f.model.baseInfo?.diskID, f.manifest.diskID)
            XCTAssertEqual(f.runtime.upgradeManifest()?.diskID, f.manifest.diskID,
                           "upgradeManifest must not require installed base diskID to match bundled manifest")

            // Stopped account shows one-click upgrade+install rather than dead-end autoUpgradeStopped or baseUpdating.
            let stoppedRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(stoppedRow.spec.text, DesktopAppUX.upgradeInstallStopped)
            XCTAssertEqual(stoppedRow.spec.open, .firstInstall)
            XCTAssertNil(stoppedRow.spec.remedy)

            // Running account shows one-click upgrade+install even before base updates.
            self.simulateRunning(f.runtime, cpus: 4, memoryMiB: 6144)
            let runningRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(runningRow.spec.text, DesktopAppUX.upgradeInstallRunning)
            XCTAssertEqual(runningRow.spec.open, .firstInstall)
            XCTAssertNil(runningRow.spec.remedy)
            f.runtime.teardown(error: nil)

            // Even if background base download fails, account upgrade succeeds independently!
            f.model.baseSetup.startBackgroundIfNeeded()
            await f.model.baseSetup.waitUntilStopped()
            if case .failed = f.model.baseSetup.backgroundPhase {} else {
                XCTFail("expected background base failure, got \(f.model.baseSetup.backgroundPhase)")
            }
            var upgradeRuns = 0
            f.runtime.runUpgradeForTesting = { _ in
                upgradeRuns += 1
                return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
            }
            f.runtime.onStartVMForTesting = { plan, _, completion in
                let instance = f.runtime.beginStartAttempt(mode: f.runtime.mode, bootLabel: nil,
                                                           resources: plan, completion: completion)
                f.runtime.desktopApps.beginVM(instance, disk: nil, registration: nil, share: nil, metadata: nil,
                                              cpus: plan.cpus, memoryMiB: UInt64(plan.memoryMiB))
                f.runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
                f.runtime.confirmGuestStartup(for: instance, desktopReady: true)
                return true
            }
            let done = self.expectation(description: "decoupled account upgrade commits with old base")
            f.runtime.start { result in
                if case .failure(let error) = result { XCTFail("unexpected start failure: \(error)") }
                done.fulfill()
            }
            await self.fulfillment(of: [done], timeout: 5)
            XCTAssertEqual(upgradeRuns, 1)
            XCTAssertEqual(downloader.upgradePrepareCalls, 1)
            XCTAssertEqual(try f.model.store.load(self.id).effectiveBaseDiskID, AccountUpgrade.legacyDiskID)
            XCTAssertEqual(f.model.store.baseInfo?.diskID, oldDiskID,
                           "base image remains old while account upgrade succeeded independently")

            // After decoupled upgrade commits, the account is ready for Claude Desktop install
            // even while the host base image is still on oldDiskID.
            f.runtime.teardown(error: nil)
            let postUpgradeRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(postUpgradeRow.spec.open, .firstInstall)
        }
    }

    @MainActor
    func testModifiedSkipDoesNotPersistAcrossFreshAppLaunch() async throws {
        let oldDiskID = "21ca8e" + String(repeating: "1", count: 58)
        let root: URL
        let paths: CCHPaths
        let manifest: RuntimeManifest
        do {
            let fixture = try makeOverviewRowFixture(
                baseManifestVersion: "13.20261204.1",
                installedBaseDiskID: oldDiskID,
                pendingFixedNode: true,
                downloader: ScriptedDownloader()
            )
            root = fixture.root
            paths = fixture.model.store.paths
            manifest = fixture.manifest
            fixture.runtime.runUpgradeForTesting = { _ in
                .init(sawCompletionMarker: false, scriptExitCode: 78, didShutDownCleanly: true)
            }
            let firstDone = expectation(description: "exit 78 sets temporary modified skip")
            fixture.runtime.start { _ in firstDone.fulfill() }
            await fulfillment(of: [firstDone], timeout: 5)
            XCTAssertEqual(fixture.runtime.systemUpgradeSkip, .modified)
            XCTAssertNil(try fixture.model.store.load(id).effectiveBaseDiskID)

            // Tear down first AppModel (simulating app quit / upgrade) so InstanceLock releases.
            fixture.model.baseSetup.stop()
            await fixture.model.baseSetup.waitUntilStopped()
            fixture.model.shutdownControl()
        }
        defer { try? FileManager.default.removeItem(at: root) }

        // Launch a fresh AppModel against the same data directory (e.g. after upgrading the app).
        let freshDownloader = ScriptedDownloader()
        let freshInputs = BaseSetup.Inputs(
            manifest: manifest,
            indexSize: 1024,
            downloader: freshDownloader,
            provisioner: StubProvisioner(),
            guestBin: StubGuestBin(dir: paths.baseDir)
        )
        let freshModel = try AppModel(paths: paths, secrets: MemorySecretStore(),
                                      baseSetupInputs: freshInputs)
        defer {
            freshModel.baseSetup.stop()
            freshModel.shutdownControl()
        }
        let freshRT = try XCTUnwrap(freshModel.runtime(id))
        XCTAssertNil(freshRT.systemUpgradeSkip, ".modified skip must never persist across app launches/upgrades")

        var rerunCount = 0
        freshRT.runUpgradeForTesting = { _ in
            rerunCount += 1
            return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
        }
        let secondDone = expectation(description: "fresh launch retries and commits upgrade")
        freshRT.start { _ in secondDone.fulfill() }
        await fulfillment(of: [secondDone], timeout: 5)
        XCTAssertEqual(rerunCount, 1)
        XCTAssertEqual(try freshModel.store.load(id).effectiveBaseDiskID, AccountUpgrade.legacyDiskID)
        XCTAssertNil(freshRT.systemUpgradeSkip)
    }

    @MainActor
    func testBackgroundBaseFailureAndInsufficientSpaceDoNotFallBackToLegacy() async throws {
        let oldDiskID = String(repeating: "1", count: 64)

        // Subcase A: background download fails -> must NOT fall back to DesktopAppUX.legacy.
        do {
            let failingDownloader = ScriptedDownloader(systemError: ComponentDownloader.Failure.invalidCacheEntry)
            try await withOverviewRowFixture(
                baseManifestVersion: "13.20261204.1",
                installedBaseDiskID: oldDiskID,
                accountBaseVersion: "13.20261101.1",
                accountBaseDiskSHA256: nil,
                downloader: failingDownloader
            ) { f in
                f.model.baseSetup.startBackgroundIfNeeded()
                await f.model.baseSetup.waitUntilStopped()
                if case .failed = f.model.baseSetup.backgroundPhase {} else {
                    XCTFail("expected .failed phase, got \(f.model.baseSetup.backgroundPhase)")
                }

                let stoppedRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
                XCTAssertEqual(stoppedRow.spec.text, DesktopAppUX.baseUpdateFailed)
                XCTAssertNotEqual(stoppedRow.spec.text, DesktopAppUX.legacy)
                XCTAssertTrue(stoppedRow.spec.red)
                XCTAssertEqual(stoppedRow.spec.remedy, .retryBase)
                XCTAssertEqual(stoppedRow.spec.remedy?.title, "重试")

                self.simulateRunning(f.runtime, cpus: 4, memoryMiB: 6144)
                let runningRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
                XCTAssertEqual(runningRow.spec.text, DesktopAppUX.baseUpdateFailed)
                XCTAssertNotEqual(runningRow.spec.text, DesktopAppUX.legacy)
                XCTAssertTrue(runningRow.spec.red)
                XCTAssertEqual(runningRow.spec.remedy, .retryBase)
                XCTAssertEqual(runningRow.spec.remedy?.title, "重试")

                // Triggering the .retryBase action retries background base download while running
                // and transitions cleanly into waitingForIdle.
                failingDownloader.setSystemError(nil)
                f.model.retryBackgroundBaseUpdate()
                let deadline = ContinuousClock.now + .seconds(3)
                while f.model.baseSetup.backgroundPhase != .waitingForIdle, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(f.model.baseSetup.backgroundPhase, .waitingForIdle)
            }
        }

        // Subcase B: background paused due to insufficient disk space -> must NOT fall back to DesktopAppUX.legacy.
        do {
            let spaceError = ComponentDownloader.Failure.insufficientDiskSpace(
                required: 5_000_000_000, available: 2_000_000_000
            )
            let spaceDownloader = ScriptedDownloader(systemError: spaceError)
            try await withOverviewRowFixture(
                baseManifestVersion: "13.20261204.1",
                installedBaseDiskID: oldDiskID,
                accountBaseVersion: "13.20261101.1",
                accountBaseDiskSHA256: nil,
                downloader: spaceDownloader
            ) { f in
                f.model.baseSetup.startBackgroundIfNeeded()
                await f.model.baseSetup.waitUntilStopped()
                XCTAssertEqual(f.model.baseSetup.backgroundPhase,
                               .pausedInsufficientDiskSpace(required: 5_000_000_000, available: 2_000_000_000))

                let stoppedRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
                XCTAssertNotEqual(stoppedRow.spec.text, DesktopAppUX.legacy)
                XCTAssertTrue(stoppedRow.spec.text.contains("空间不足"), "got: \(stoppedRow.spec.text)")
                XCTAssertTrue(stoppedRow.spec.red)
                XCTAssertEqual(stoppedRow.spec.remedy, .retryBase)
                XCTAssertEqual(stoppedRow.spec.remedy?.title, "重试")

                self.simulateRunning(f.runtime, cpus: 4, memoryMiB: 6144)
                let runningRow = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
                XCTAssertNotEqual(runningRow.spec.text, DesktopAppUX.legacy)
                XCTAssertTrue(runningRow.spec.text.contains("空间不足"), "got: \(runningRow.spec.text)")
                XCTAssertTrue(runningRow.spec.red)
                XCTAssertEqual(runningRow.spec.remedy, .retryBase)
                XCTAssertEqual(runningRow.spec.remedy?.title, "重试")

                // Triggering .retryBase after space recovers resumes background download.
                spaceDownloader.setSystemError(nil)
                f.model.retryBackgroundBaseUpdate()
                let deadline = ContinuousClock.now + .seconds(3)
                while f.model.baseSetup.backgroundPhase != .waitingForIdle, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(f.model.baseSetup.backgroundPhase, .waitingForIdle)
            }
        }
    }

    // MARK: - Issue #388: One-click Claude Desktop orchestration & dead-end elimination

    @MainActor
    func testOldDiskAutoUpgradeableAccountIsInstallableInExtensionsSheetThenShowsOneClickInOverview() async throws {
        try await withOverviewRowFixture(downloader: ScriptedDownloader()) { f in
            let verified = try XCTUnwrap(f.model.store.desktopCatalog.index)
            f.model.store.desktopCatalog.setIndexForTesting(verified, library: DesktopAppLibrary())
            XCTAssertTrue(f.runtime.canAutoUpgradeSystem)

            // 1. Empty local cache -> hidden in Overview (installed-only rule).
            XCTAssertNil(f.model.desktopRow(for: f.runtime))

            // 2. In ExtensionsSheet, selectableDiskIDs falls back to the auto-upgrade target disk ID
            //    so Claude Desktop is installable (action == .install), never dead-ended as 暂无兼容版本.
            let applications = f.model.extensionsCatalog.applications
            XCTAssertTrue(applications.selectableDiskIDs.contains(f.targetDiskID))
            applications.apply(index: verified, hostVersion: "0.1.29")
            guard case .loaded(let items) = applications.listing else {
                return XCTFail("Expected loaded desktop app listing")
            }
            XCTAssertEqual(items.count, 1)
            XCTAssertNil(items.first?.block, "Auto-upgradeable old-disk account must be able to install from ExtensionsSheet")
            XCTAssertEqual(applications.visibleSpec?.rows.first?.action, .install)

            // 3. Once cached locally, Overview surfaces the 1-click 安装并打开 row.
            var cachedLibrary = DesktopAppLibrary()
            cachedLibrary.entries = [.init(app: verified.apps[0])]
            f.model.store.desktopCatalog.setIndexForTesting(verified, library: cachedLibrary)
            let row = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(row.spec.open, .firstInstall)
            XCTAssertEqual(row.spec.text, DesktopAppUX.upgradeInstallStopped)
        }
    }

    @MainActor
    func testOverviewHidesUncachedDesktopAppAndOneClickUpgradeWorksWhenCached() async throws {
        try await withOverviewRowFixture(downloader: ScriptedDownloader()) { f in
            // Remove local cached bundle so library is empty while signed index is loaded:
            // Overview must NOT show an uninstalled/uncached desktop app solely because listed != nil.
            let verified = try XCTUnwrap(f.model.store.desktopCatalog.index)
            f.model.store.desktopCatalog.setIndexForTesting(verified, library: DesktopAppLibrary())
            XCTAssertTrue(f.model.store.desktopCatalog.library?.entries.isEmpty == true)
            self.simulateRunning(f.runtime, cpus: 2, memoryMiB: 3072)
            XCTAssertNil(f.model.desktopRow(for: f.runtime),
                         "Uncached & uninstalled desktop app must stay hidden in Overview even when index is loaded")

            // Once cached locally, running old 3GB/2CPU account gets actionable one-click install row in Overview.
            var cachedLibrary = DesktopAppLibrary()
            cachedLibrary.entries = [.init(app: verified.apps[0])]
            f.model.store.desktopCatalog.setIndexForTesting(verified, library: cachedLibrary)
            let row = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(row.spec.open, .firstInstall)
            XCTAssertEqual(row.spec.text, DesktopAppUX.upgradeInstallRunning)

            // Clicking install pops ONE consolidated confirmation merging restart warning + permission scope.
            f.model.requestDesktopOpen(f.runtime)
            guard case .desktopOpen(let prompt)? = f.model.dialog else {
                return XCTFail("Expected single consolidated desktopOpen confirmation dialog")
            }
            XCTAssertTrue(prompt.needsRestart)
            XCTAssertTrue(prompt.needsSystemUpgrade)
            XCTAssertTrue(prompt.message.contains("需要重启 \(f.runtime.config.displayName)（约 1 分钟），请先保存工作。"))
            XCTAssertTrue(prompt.message.contains(DesktopAppUX.permissionNote))
            f.model.dialog = nil

            var stopCount = 0
            var upgradeRuns = 0
            var bootPlans: [(VMResourcePlan, VMBootPurpose)] = []
            var observedProgressWhileUpgrading: String?

            f.runtime.onStopForTesting = { done in
                stopCount += 1
                done()
            }
            f.runtime.runUpgradeForTesting = { _ in
                upgradeRuns += 1
                observedProgressWhileUpgrading = await MainActor.run {
                    f.model.desktopRow(for: f.runtime)?.spec.text
                }
                return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
            }
            f.runtime.onStartVMForTesting = { plan, purpose, completion in
                bootPlans.append((plan, purpose))
                // Stop after proving the single post-upgrade boot requests 6 GB / 4 CPU (.desktopApp).
                completion?(.failure(CancellationError()))
                return true
            }

            f.model.acceptDesktopOpen(prompt, install: true)
            let deadline = ContinuousClock.now + .seconds(5)
            while bootPlans.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }

            XCTAssertEqual(stopCount, 1, "Must stop the old running VM once")
            XCTAssertEqual(upgradeRuns, 1, "Must run AccountUpgrade pre-boot in the same cycle")
            XCTAssertEqual(bootPlans.count, 1, "Must boot exactly once after upgrade (zero double reboot)")
            XCTAssertEqual(bootPlans.first?.0, VMResourcePlan(cpus: 4, memoryMiB: 6144))
            XCTAssertEqual(bootPlans.first?.1, .desktopApp)
            XCTAssertEqual(observedProgressWhileUpgrading, "正在更新系统组件…")
            XCTAssertEqual(try f.model.store.load(self.id).effectiveBaseDiskID, AccountUpgrade.legacyDiskID)
            XCTAssertNil(f.model.dialog, "Must never pop a second confirmation dialog")
        }
    }

    @MainActor
    func testUnsupportedShowsRecheckAndRetryUpgradeClearsModifiedSkip() async throws {
        let manifest = try bundledRuntimeManifest()
        try await withOverviewRowFixture(
            accountBaseVersion: "13.20261204.1",
            accountBaseDiskSHA256: String(repeating: "d", count: 64),
            accountBaseDiskID: nil,
            accountEffectiveBaseDiskID: manifest.diskID,
            revokeDesktopApp: true
        ) { f in
            let row = try XCTUnwrap(f.model.desktopRow(for: f.runtime))
            XCTAssertEqual(row.spec.text, DesktopAppUX.unsupported)
            XCTAssertEqual(row.spec.remedy, .recheckCatalog)
            XCTAssertEqual(row.spec.remedy?.title, "重新检查")
        }

        try await withOverviewRowFixture { f in
            f.runtime.prepareUpgradePackages = { _ in true }
            f.runtime.runUpgradeForTesting = { step in
                step("path-28")
                return .init(sawCompletionMarker: false, scriptExitCode: 78, didShutDownCleanly: true)
            }
            let done = self.expectation(description: "modified skip recorded")
            f.runtime.start { _ in done.fulfill() }
            await self.fulfillment(of: [done], timeout: 5)
            XCTAssertEqual(f.runtime.systemUpgradeSkip, .modified)
            XCTAssertEqual(f.runtime.upgradeModifiedPaths, ["/home/claude/.config/openbox/autostart"])

            // Clicking retry opens the consolidated confirmation WITHOUT clearing skip/paths yet (N2).
            f.model.desktopCoordinator.retryAccountUpgrade(for: f.runtime)
            XCTAssertEqual(f.runtime.systemUpgradeSkip, .modified)
            XCTAssertEqual(f.runtime.upgradeModifiedPaths, ["/home/claude/.config/openbox/autostart"])
            guard case .desktopOpen(let retryPrompt)? = f.model.dialog else {
                return XCTFail("Expected retryAccountUpgrade to enter consolidated install flow")
            }
            XCTAssertTrue(retryPrompt.needsSystemUpgrade)
            XCTAssertTrue(retryPrompt.clearsUpgradeSkip)
            XCTAssertFalse(retryPrompt.needsRestart)
            XCTAssertTrue(retryPrompt.message.contains(DesktopAppUX.stoppedUpgradeNote))

            // Cancelling the dialog preserves modified skip & detected path(s).
            f.model.dialog = nil
            XCTAssertEqual(f.runtime.systemUpgradeSkip, .modified)
            XCTAssertEqual(f.runtime.upgradeModifiedPaths, ["/home/claude/.config/openbox/autostart"])

            // Confirming the dialog clears the skip and starts the single desktop-resource upgrade boot.
            f.runtime.runUpgradeForTesting = { _ in
                .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
            }
            var booted = false
            f.runtime.onStartVMForTesting = { _, _, completion in
                booted = true
                completion?(.failure(CancellationError()))
                return true
            }
            f.model.desktopCoordinator.retryAccountUpgrade(for: f.runtime)
            guard case .desktopOpen(let confirmedPrompt)? = f.model.dialog else {
                return XCTFail("Expected retry prompt again after cancel")
            }
            f.model.dialog = nil
            f.model.acceptDesktopOpen(confirmedPrompt, install: true)
            let deadline = ContinuousClock.now + .seconds(5)
            while !booted, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(booted)
            XCTAssertNil(f.runtime.systemUpgradeSkip)
            XCTAssertTrue(f.runtime.upgradeModifiedPaths.isEmpty)
        }
    }

    func testManagedUpgradePathsMatchAll36ScriptSteps() {
        XCTAssertEqual(AccountRuntime.managedUpgradePaths.count, 36)
        XCTAssertEqual(AccountRuntime.modifiedUpgradePaths(from: ["paths", "path-1"]), ["/usr/local/bin/cch-chromium"])
        XCTAssertEqual(AccountRuntime.modifiedUpgradePaths(from: ["paths", "path-29"]), ["/home/claude/.bash_profile"])
        XCTAssertEqual(AccountRuntime.modifiedUpgradePaths(from: ["paths", "path-36"]), ["/usr/local/lib/cchouse/desktop-bin/xdg-open"])
        XCTAssertEqual(AccountRuntime.modifiedUpgradePaths(from: ["packages", "chromium"]), ["系统软件包（chromium）"])
        XCTAssertEqual(AccountRuntime.modifiedUpgradePaths(from: ["paths", "path-99"]), [])
    }

}

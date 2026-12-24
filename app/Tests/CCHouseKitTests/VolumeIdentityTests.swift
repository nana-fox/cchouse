import CCHCore
import CryptoKit
import XCTest
@testable import CCHouseKit

/// #562: st_dev is a mount-time number. A restarted Mac can renumber the volume that holds an
/// approved folder and an account disk while the objects themselves are untouched.
final class VolumeIdentityTests: XCTestCase {
    private let id = AccountID("volume")!
    private let original = Data("original".utf8)
    private let target = String(repeating: "a", count: 64)
    private let otherVolume = "00000000-0000-4000-8000-000000000562"
    private var base: URL!

    override func setUpWithError() throws {
        let created = FileManager.default.temporaryDirectory.appendingPathComponent("cch-volume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
        base = URL(fileURLWithPath: try XCTUnwrap(FolderPolicy.realPath(created.path)), isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: created) }
    }

    // MARK: Helpers

    /// Writes in place: a restart rewrites no file, so extended attributes must stay as they were.
    private func edit(_ file: URL, _ change: (inout [String: Any]) throws -> Void) throws {
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        try change(&fields)
        try overwrite(file, with: JSONSerialization.data(withJSONObject: fields))
    }

    private func overwrite(_ file: URL, with data: Data) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
    }

    /// What a record written before the restart looks like now: only the device number differs.
    private func renumber(_ value: Any?) throws -> [String: Any] {
        var disk = try XCTUnwrap(value as? [String: Any])
        disk["device"] = try XCTUnwrap(disk["device"] as? Int) + 1
        return disk
    }

    private func renumberRegistration(_ file: URL) throws {
        try edit(file) { $0["disk_file_identity"] = try renumber($0["disk_file_identity"]) }
    }

    private func project() throws -> String {
        let path = base.appendingPathComponent("proj").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func folder(_ path: String, edit change: (inout [String: Any]) -> Void = { _ in }) throws -> AccountConfig.SharedFolder {
        let approved = FolderPolicy.makeFolder(try FolderPolicy.inspect(path), existing: [])
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(approved)) as? [String: Any])
        change(&fields)
        return try JSONDecoder().decode(AccountConfig.SharedFolder.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    private func renumberFolder(_ fields: inout [String: Any]) {
        fields["host_dev"] = (fields["host_dev"] as? UInt64 ?? 0) + 1
    }

    private func pin(_ folder: AccountConfig.SharedFolder) throws -> PinnedFolder {
        try FolderPolicy.pin(folder, home: "/nonexistent-home", dataRoot: "/nonexistent-data")
    }

    private func assertChanged(_ folder: AccountConfig.SharedFolder, line: UInt = #line) {
        XCTAssertThrowsError(try pin(folder), line: line) {
            XCTAssertEqual($0 as? FolderCheckError, .changed(folder.hostPath), line: line)
        }
    }

    private func makeStore() throws -> AccountStore {
        let paths = CCHPaths(root: base.appendingPathComponent("data"))
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let hash = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        try original.write(to: paths.baseDisk)
        try original.write(to: paths.baseEFI)
        try BaseManifest(version: "13.20261204.1", diskID: hash, diskSHA256: hash,
                         diskSize: UInt64(original.count), efiSHA256: hash).encoded().write(to: paths.baseManifest)
        _ = try store.create(id: id, displayName: "卷", network: .offline, node: nil, secret: nil, probe: nil)
        return store
    }

    private func inspect(_ store: AccountStore) -> DesktopAppRegistration.Inspection {
        DesktopAppRegistration.inspect(in: store.paths.accountDir(id), disk: store.paths.disk(id), root: store.paths.root)
    }

    private func relaunch(_ store: AccountStore) -> (AccountStore, AccountStore.Recovery) {
        let fresh = AccountStore(paths: store.paths, secrets: MemorySecretStore())
        return (fresh, fresh.recoverInterruptedTransactions())
    }

    private func journalFile(_ store: AccountStore) -> URL {
        store.paths.accountsDir.appendingPathComponent(".txn/\(id.rawValue)/op.json")
    }

    // MARK: Folders

    func testApprovedFolderSurvivesDeviceRenumbering() throws {
        let path = try project()
        let pinned = try pin(folder(path, edit: renumberFolder))
        XCTAssertEqual(pinned.identity, try FolderPolicy.inspect(path).identity)
        XCTAssertTrue(pinned.isStillInPlace)
    }

    func testAttachUsesTheVerifiedIdentityAfterDeviceRenumbering() throws {
        let path = try project()
        let outcome = AttachCwd.strict(.host(path), share: .ask, tty: true, folders: [try folder(path, edit: renumberFolder)],
                                       home: "/nonexistent-home", dataRoot: "/nonexistent-data")
        guard case .mounted(_, _, _, let root) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(root.identity, try FolderPolicy.inspect(path).identity)
    }

    func testFolderOnAnotherVolumeIsRefusedEvenWithEqualNumbers() throws {
        assertChanged(try folder(try project()) { $0["host_volume_uuid"] = self.otherVolume })
    }

    func testFolderWithoutVolumeEvidenceNeedsTheOriginalDevice() throws {
        let path = try project()
        let legacy = try folder(path) { $0["host_volume_uuid"] = nil }
        XCTAssertNoThrow(try pin(legacy))
        let recorded = FolderPolicy.recordingVolume(legacy, home: "/nonexistent-home", dataRoot: "/nonexistent-data")
        XCTAssertEqual(recorded.hostVolume, try XCTUnwrap(FolderPolicy.inspect(path).volume))

        let stale = try folder(path) { self.renumberFolder(&$0); $0["host_volume_uuid"] = nil }
        assertChanged(stale)
        XCTAssertNil(FolderPolicy.recordingVolume(stale, home: "/nonexistent-home", dataRoot: "/nonexistent-data").hostVolume)
    }

    func testRecreatedOrRelinkedFolderIsRefusedOnTheSameVolume() throws {
        let path = try project()
        let approved = try folder(path, edit: renumberFolder)
        try FileManager.default.moveItem(atPath: path, toPath: path + "-old")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        assertChanged(approved)
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: path + "-old")
        assertChanged(approved)
    }

    func testVolumeMatchesTheSystemValue() throws {
        let path = try project()
        let system = try XCTUnwrap(URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        XCTAssertEqual(try FolderPolicy.inspect(path).volume, UUID(uuidString: system))
    }

    func testConfirmationRefusesAnotherVolumeWithEqualNumbers() throws {
        func confirm(_ shown: FolderSnapshot) throws -> FolderSnapshot {
            try FolderPolicy.revalidate(shown, home: "/nonexistent-home", dataRoot: "/nonexistent-data")
        }
        var shown = try FolderPolicy.inspect(try project())
        let volume = try XCTUnwrap(shown.volume)
        XCTAssertEqual(try confirm(shown).volume, volume)
        shown.volume = nil
        XCTAssertEqual(try confirm(shown).volume, volume)
        shown.volume = UUID(uuidString: otherVolume)
        XCTAssertThrowsError(try confirm(shown)) {
            XCTAssertEqual($0 as? FolderCheckError, .changed(shown.realPath))
        }
    }

    // MARK: Desktop registration

    private let attribute = "com.cchouse.disk-volume-uuid"

    private func setAttribute(_ file: URL, _ value: String) {
        XCTAssertEqual(setxattr(file.path, attribute, value, value.utf8.count, 0, 0), 0)
    }

    private func attributeValue(_ file: URL) -> String? {
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = getxattr(file.path, attribute, &bytes, bytes.count, 0, 0)
        return count < 0 ? nil : String(decoding: bytes.prefix(count), as: UTF8.self)
    }

    private func denyEveryone(_ rights: String, on url: URL) throws {
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", "everyone deny \(rights)", url.path]
        try chmod.run()
        chmod.waitUntilExit()
        XCTAssertEqual(chmod.terminationStatus, 0)
    }

    /// Nothing may trust the record, and nothing may replace the evidence with a fresh UUID.
    private func assertUnreadable(_ store: AccountStore, _ label: String, line: UInt = #line) throws {
        let file = store.paths.accountDesktopAppsFile(id), directory = store.paths.accountDir(id)
        let contents = try Data(contentsOf: file)
        XCTAssertEqual(inspect(store), .unreadable, label, line: line)
        XCTAssertThrowsError(try DesktopAppRegistration.recordVolume(in: directory, root: store.paths.root), label, line: line)
        XCTAssertThrowsError(try DesktopAppRegistration.admitDevice(
            in: directory, root: store.paths.root, disk: DesktopDiskIdentity(disk: store.paths.disk(id))), label, line: line)
        XCTAssertEqual(try Data(contentsOf: file), contents, label, line: line)
    }

    func testDamagedVolumeEvidenceIsRefusedAndKept() throws {
        let store = try makeStore(), file = store.paths.accountDesktopAppsFile(id)
        for damaged in ["", "malformed", String(repeating: "z", count: 36), otherVolume + "0"] {
            setAttribute(file, damaged)
            try assertUnreadable(store, damaged)
            XCTAssertEqual(attributeValue(file), damaged)
        }
    }

    func testUnreadableVolumeEvidenceIsNotTreatedAsAbsent() throws {
        let store = try makeStore(), file = store.paths.accountDesktopAppsFile(id)
        try denyEveryone("readextattr", on: file)
        try assertUnreadable(store, "readextattr")
    }

    func testFailedVolumeWriteKeepsTheOriginalRecord() throws {
        let store = try makeStore(), file = store.paths.accountDesktopAppsFile(id), directory = store.paths.accountDir(id)
        XCTAssertEqual(removexattr(file.path, attribute, 0), 0)
        func inode() throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
        }
        let contents = try Data(contentsOf: file), before = try XCTUnwrap(inode())
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        // Inherited by the temporary file, so only attaching the attribute fails.
        try denyEveryone("writeextattr,file_inherit,only_inherit", on: directory)
        XCTAssertThrowsError(try DesktopAppRegistration.recordVolume(in: directory, root: store.paths.root))
        XCTAssertEqual(try Data(contentsOf: file), contents)
        XCTAssertEqual(try inode(), before)
        XCTAssertNil(attributeValue(file))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), names)
        guard case .matched = inspect(store) else { return XCTFail("\(inspect(store))") }
    }

    /// Runs the ordinary start up to the point where the VM would be built.
    @MainActor
    private func startUpToVM(_ store: AccountStore) async throws -> AccountRuntime {
        let rt = AccountRuntime(config: try store.load(id), store: store)
        rt.upgradeManifest = { nil }
        let reached = expectation(description: "VM construction reached")
        rt.onStartVMForTesting = { _, _, completion in
            reached.fulfill()
            completion?(.failure(CancellationError()))
            return true
        }
        rt.start()
        await fulfillment(of: [reached], timeout: 5)
        return rt
    }

    @MainActor
    func testStartAddsVolumeEvidenceToMatchingRecords() async throws {
        let store = try makeStore(), file = store.paths.accountDesktopAppsFile(id)
        XCTAssertEqual(removexattr(file.path, attribute, 0), 0)
        let volume = try XCTUnwrap(DesktopDiskIdentity(disk: store.paths.disk(id)).volume)
        let current = try folder(try project()) { $0["host_volume_uuid"] = nil }
        let stalePath = base.appendingPathComponent("stale").path
        try FileManager.default.createDirectory(atPath: stalePath, withIntermediateDirectories: false)
        let stale = try folder(stalePath) { self.renumberFolder(&$0); $0["host_volume_uuid"] = nil; $0["guest_mount"] = "/home/claude/share/stale" }
        var config = try store.load(id)
        config.sharedFolders = [current, stale]
        _ = try store.save(config)

        let rt = try await startUpToVM(store)
        XCTAssertEqual(attributeValue(file), volume.uuidString)
        let saved = try store.load(id).sharedFolders
        XCTAssertEqual(saved.map(\.hostVolume), [volume, nil])
        XCTAssertEqual(saved.map(\.hostDev), [current.hostDev, stale.hostDev])
        XCTAssertEqual(rt.config.sharedFolders, saved)
    }

    @MainActor
    func testDeniedBackfillStillBootsWithoutDesktopAndReportsFailure() async throws {
        let store = try makeStore(), file = store.paths.accountDesktopAppsFile(id)
        XCTAssertEqual(removexattr(file.path, attribute, 0), 0)
        let before = try Data(contentsOf: file)
        try denyEveryone("writeextattr,file_inherit,only_inherit", on: store.paths.accountDir(id))
        let rt = try await startUpToVM(store)
        XCTAssertTrue(rt.lastError?.contains("无法保存桌面应用登记") == true)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertNil(attributeValue(file))
    }

    @MainActor
    func testStartKeepsDamagedVolumeEvidence() async throws {
        let store = try makeStore(), file = store.paths.accountDesktopAppsFile(id)
        setAttribute(file, "malformed")
        let contents = try Data(contentsOf: file)
        _ = try await startUpToVM(store)
        XCTAssertEqual(attributeValue(file), "malformed")
        XCTAssertEqual(try Data(contentsOf: file), contents)
        XCTAssertEqual(inspect(store), .unreadable)
    }

    private func assertMismatch(_ store: AccountStore, line: UInt = #line) {
        guard case .diskMismatch = inspect(store) else { return XCTFail("\(inspect(store))", line: line) }
    }

    func testOnlyMissingHistoricalVolumeWithLiveUUIDAllowsANewGrant() throws {
        let store = try makeStore(), file = store.paths.accountDesktopAppsFile(id)
        let live = try DesktopDiskIdentity(disk: store.paths.disk(id))
        func candidate() -> DesktopAppRegistration.Grant? { .init(inspect(store), current: live) }
        try renumberRegistration(file)
        setAttribute(file, otherVolume)
        XCTAssertNil(candidate())
        setAttribute(file, "bad")
        XCTAssertNil(candidate())
        XCTAssertEqual(removexattr(file.path, attribute, 0), 0)
        let legacy = try Data(contentsOf: file)
        let grant = try XCTUnwrap(candidate())
        var missing = live
        missing.volume = nil
        XCTAssertNil(DesktopAppRegistration.Grant(inspect(store), current: missing))
        for key in ["inode", "birthtime_sec", "birthtime_nsec"] {
            try overwrite(file, with: legacy)
            try edit(file) { fields in
                var disk = try XCTUnwrap(fields["disk_file_identity"] as? [String: Any])
                disk[key] = (try XCTUnwrap(disk[key] as? Int) + 1) % 1_000_000_000
                fields["disk_file_identity"] = disk
            }
            XCTAssertNil(candidate(), key)
        }
        try overwrite(file, with: legacy)
        XCTAssertEqual(store.prepareDesktopRegistration(id), .diskMismatch(grant.previous))
        XCTAssertEqual(try Data(contentsOf: file), legacy)
        XCTAssertNil(attributeValue(file))
    }

    func testGrantAttributeAndRenameFailuresLeaveOriginalIntact() throws {
        let store = try makeStore(), file = store.paths.accountDesktopAppsFile(id)
        let directory = store.paths.accountDir(id)
        try renumberRegistration(file)
        XCTAssertEqual(removexattr(file.path, attribute, 0), 0)
        let grant = try XCTUnwrap(DesktopAppRegistration.Grant(inspect(store), current: DesktopDiskIdentity(disk: store.paths.disk(id))))
        let original = try Data(contentsOf: file)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        let owner = try XCTUnwrap(store.reserve(.desktopApps, for: id))
        defer { store.release(owner) }
        var reachedRename = false
        store.diskCheckpoint = { if $0 == "desktop.beforeRename" { reachedRename = true } }
        func assertUnchanged() throws {
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertNil(attributeValue(file))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), names)
            XCTAssertEqual(inspect(store), .diskMismatch(grant.previous))
        }
        // An immutable destination refuses renameat after the private file is synced.
        XCTAssertEqual(chflags(file.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(file.path, 0) }
        XCTAssertThrowsError(try store.authorizeDesktop(grant, owner: owner))
        XCTAssertTrue(reachedRename)
        try assertUnchanged()
        XCTAssertEqual(chflags(file.path, 0), 0)
        reachedRename = false
        try denyEveryone("writeextattr,file_inherit,only_inherit", on: directory)
        XCTAssertThrowsError(try store.authorizeDesktop(grant, owner: owner)) { XCTAssertTrue($0 is POSIXError) }
        XCTAssertFalse(reachedRename)
        try assertUnchanged()
    }

    func testFailedGrantStagingLeavesOriginalAndRetryCreatesOneGeneration() throws {
        let store = try makeStore(), file = store.paths.accountDesktopAppsFile(id)
        let directory = store.paths.accountDir(id)
        let live = try DesktopDiskIdentity(disk: store.paths.disk(id))
        XCTAssertEqual(removexattr(file.path, attribute, 0), 0)
        try renumberRegistration(file)
        let grant = try XCTUnwrap(DesktopAppRegistration.Grant(inspect(store), current: live))
        let bytes = try Data(contentsOf: file)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        let fresh = DesktopAppRegistration(disk: live, neverAdmitted: false)
        XCTAssertThrowsError(try fresh.write(in: directory, root: store.paths.root) { throw POSIXError(.ENOSPC) })
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertNil(attributeValue(file))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), names)
        let permit = try XCTUnwrap(store.reserve(.desktopApps, for: id))
        try store.authorizeDesktop(grant, owner: permit)
        store.release(permit)
        let committed = try Data(contentsOf: file)
        let (next, _) = relaunch(store)
        guard case .matched(let after) = next.prepareDesktopRegistration(id) else { return XCTFail() }
        XCTAssertEqual(after.disk, live)
        XCTAssertFalse(after.neverAdmitted)
        XCTAssertEqual(try Data(contentsOf: file), committed)
        XCTAssertNotEqual(after.diskGeneration, grant.previous.diskGeneration)
    }

    func testStartupScanSkipsOwnedOrDamagedRegistrationAndBackfillsOtherAccounts() throws {
        let store = try makeStore(), file = store.paths.accountDesktopAppsFile(id)
        let other = try XCTUnwrap(AccountID("second"))
        _ = try store.create(id: other, displayName: "另一个", network: .offline, node: nil, secret: nil, probe: nil)
        let healthy = store.paths.accountDesktopAppsFile(other)
        XCTAssertEqual(removexattr(healthy.path, attribute, 0), 0)
        let permit = try XCTUnwrap(store.reserve(.reset, for: other))
        XCTAssertEqual(store.prepareDesktopRegistration(other), .unreadable)
        XCTAssertNil(attributeValue(healthy))
        store.release(permit)
        setAttribute(file, "broken")
        for config in store.loadAll() { _ = store.prepareDesktopRegistration(config.id) }
        XCTAssertEqual(attributeValue(file), "broken")
        XCTAssertNotNil(attributeValue(healthy))
        try renumberRegistration(healthy)
        guard case .matched = store.prepareDesktopRegistration(other) else { return XCTFail() }
    }

    func testRegistrationForAnotherVolumeIsRefusedEvenWithEqualNumbers() throws {
        let store = try makeStore()
        XCTAssertEqual(setxattr(store.paths.accountDesktopAppsFile(id).path, attribute, otherVolume, otherVolume.utf8.count, 0, 0), 0)
        assertMismatch(store)
    }

    func testRegistrationWithoutVolumeEvidenceNeedsTheOriginalDevice() throws {
        let store = try makeStore(), file = store.paths.accountDesktopAppsFile(id), directory = store.paths.accountDir(id)
        XCTAssertEqual(removexattr(file.path, attribute, 0), 0)
        guard case .matched = inspect(store) else { return XCTFail("\(inspect(store))") }
        let contents = try Data(contentsOf: file)
        try renumberRegistration(file)
        assertMismatch(store)
        try DesktopAppRegistration.recordVolume(in: directory, root: store.paths.root)
        assertMismatch(store)

        // Under the original number the same record is still trusted, and can then outlive the mount.
        try overwrite(file, with: contents)
        try DesktopAppRegistration.recordVolume(in: directory, root: store.paths.root)
        try renumberRegistration(file)
        guard case .matched = inspect(store) else { return XCTFail("\(inspect(store))") }
    }

    func testReplacedDiskIsRefusedOnTheSameVolume() throws {
        let store = try makeStore(), disk = store.paths.disk(id)
        try FileManager.default.moveItem(at: disk, to: base.appendingPathComponent("moved.raw"))
        try original.write(to: disk)
        try renumberRegistration(store.paths.accountDesktopAppsFile(id))
        assertMismatch(store)
    }

    /// Released versions refuse unknown keys, so the JSON must keep the shape they wrote.
    func testRegistrationJSONKeepsTheReleasedKeys() throws {
        let store = try makeStore()
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: store.paths.accountDesktopAppsFile(id))) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["version", "account_instance_uuid", "disk_generation", "disk_file_identity",
                                          "never_admitted", "apps"])
        XCTAssertEqual(Set(try XCTUnwrap(fields["disk_file_identity"] as? [String: Any]).keys),
                       ["device", "inode", "birthtime_sec", "birthtime_nsec"])
    }

    func testFreshCloneRegistrationSurvivesDeviceRenumbering() throws {
        let store = try makeStore()
        try renumberRegistration(store.paths.accountDesktopAppsFile(id))
        guard case .matched(let record) = inspect(store) else { return XCTFail("\(inspect(store))") }
        XCTAssertEqual(record.disk, try DesktopDiskIdentity(disk: store.paths.disk(id)))
    }

    // MARK: Transactions

    private func renumberUpgrade(_ store: AccountStore, edit change: (inout [String: Any]) -> Void = { _ in }) throws {
        try edit(journalFile(store)) { fields in
            var upgrade = try XCTUnwrap(fields["upgrade"] as? [String: Any])
            upgrade["original"] = try renumber(upgrade["original"])
            upgrade["backup"] = try renumber(upgrade["backup"])
            var registration = try XCTUnwrap(upgrade["registration"] as? [String: Any])
            registration["disk_file_identity"] = try renumber(registration["disk_file_identity"])
            upgrade["registration"] = registration
            change(&upgrade)
            fields["upgrade"] = upgrade
        }
    }

    func testUpgradeInterruptedAfterTheSwapSettlesAfterDeviceRenumbering() throws {
        let store = try makeStore(), file = store.paths.accountDesktopAppsFile(id)
        let permit = try XCTUnwrap(store.reserve(.desktopApps, for: id))
        let backup = try store.beginUpgrade(permit, target: target).appendingPathComponent("backup.raw")
        let upgraded = try DesktopDiskIdentity(disk: store.paths.disk(id)), kept = try DesktopDiskIdentity(disk: backup)
        store.diskCheckpoint = { [weak store] step in
            if step == "upgrade.swapped" { store?.closeAccountWrites() }
        }
        XCTAssertThrowsError(try store.recoverAccount(id, owner: permit))
        XCTAssertEqual(try DesktopDiskIdentity(disk: store.paths.disk(id)), kept)
        XCTAssertEqual(try DesktopDiskIdentity(disk: backup), upgraded)
        try renumberRegistration(file)
        try renumberUpgrade(store)

        let (fresh, recovery) = relaunch(store)
        XCTAssertTrue(recovery.failed.isEmpty, "\(recovery.failed)")
        XCTAssertFalse(fresh.transactionPending(id))
        XCTAssertEqual(try DesktopDiskIdentity(disk: store.paths.disk(id)), kept)
        guard case .matched(let record) = inspect(fresh) else { return XCTFail("\(inspect(fresh))") }
        XCTAssertEqual(record.disk, kept)
        XCTAssertEqual(attributeValue(file), kept.volume?.uuidString)
    }

    func testInterruptedUpgradeRollsBackAfterDeviceRenumbering() throws {
        let store = try makeStore()
        let permit = try XCTUnwrap(store.reserve(.desktopApps, for: id))
        try store.beginUpgrade(permit, target: target)
        try renumberRegistration(store.paths.accountDesktopAppsFile(id))
        try renumberUpgrade(store)
        let (fresh, recovery) = relaunch(store)
        XCTAssertTrue(recovery.failed.isEmpty, "\(recovery.failed)")
        XCTAssertNil(try fresh.load(id).effectiveBaseDiskID)
        guard case .matched = inspect(fresh) else { return XCTFail("\(inspect(fresh))") }
        // The rolled-back disk is a different file. Its record must survive the next restart too.
        try renumberRegistration(store.paths.accountDesktopAppsFile(id))
        guard case .matched = inspect(fresh) else { return XCTFail("\(inspect(fresh))") }
    }

    private struct Interrupted: Error {}

    private func interruptResetCleanup(_ store: AccountStore) throws {
        store.diskCheckpoint = { [weak store] step in
            if step == "media.cleanupReady" { store?.closeAccountWrites() }
        }
        XCTAssertThrowsError(try store.reset(id))
        XCTAssertTrue(store.transactionPending(id))
    }

    @MainActor
    private func scheduleGrantBeforeReset(_ store: AccountStore) throws -> (AccountRuntime, AccountTxn.Permit) {
        let file = store.paths.accountDesktopAppsFile(id)
        try renumberRegistration(file)
        XCTAssertEqual(removexattr(file.path, attribute, 0), 0)
        let rt = AccountRuntime(config: try store.load(id), store: store)
        rt.vmState = .running
        try rt.authorizeDesktop(XCTUnwrap(rt.desktopApps.presentation.grant))
        let owner = try XCTUnwrap(rt.beginOperation(.reset))
        rt.teardown(error: nil)
        XCTAssertNotNil(rt.deferredDesktopGrant)
        return (rt, owner)
    }

    @MainActor
    func testResetDiscardsScheduledGrantBeforeRestartAndNextStop() async throws {
        let store = try makeStore()
        let (rt, owner) = try scheduleGrantBeforeReset(store)
        try await rt.resetDisks(owner: owner)
        XCTAssertNil(rt.deferredDesktopGrant)
        let fresh = try XCTUnwrap(inspect(store).matchedRecord)
        XCTAssertTrue(fresh.neverAdmitted)
        rt.vmState = .running
        rt.finishOperation(owner)
        rt.teardown(error: nil)
        XCTAssertFalse(rt.desktopGrantFailed)
        XCTAssertNil(rt.workspaceBannerError)
        XCTAssertEqual(inspect(store), .matched(fresh))
    }

    @MainActor
    func testResetClearsPreviousGrantFailure() async throws {
        let store = try makeStore()
        let rt = AccountRuntime(config: try store.load(id), store: store)
        rt.desktopGrantFailed = true
        let owner = try XCTUnwrap(rt.beginOperation(.reset))
        defer { rt.finishOperation(owner) }
        try await rt.resetDisks(owner: owner)
        XCTAssertFalse(rt.desktopGrantFailed)
    }

    @MainActor
    func testResetRollbackKeepsScheduledGrantForOriginalDisk() async throws {
        let store = try makeStore()
        let (rt, owner) = try scheduleGrantBeforeReset(store)
        let grant = try XCTUnwrap(rt.deferredDesktopGrant)
        let efi = store.paths.baseEFI
        store.diskCheckpoint = { point in
            if point == "reset.cloneDisk" { try? FileManager.default.removeItem(at: efi) }
        }
        do {
            try await rt.resetDisks(owner: owner)
            XCTFail("reset unexpectedly succeeded")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: efi.path))
            XCTAssertFalse(store.transactionPending(id))
        }
        XCTAssertEqual(rt.deferredDesktopGrant, grant)
        XCTAssertEqual(inspect(store), .diskMismatch(grant.previous))
        rt.finishOperation(owner)
        XCTAssertNil(rt.deferredDesktopGrant)
        XCTAssertFalse(rt.desktopGrantFailed)
        XCTAssertEqual(inspect(store).matchedRecord?.disk, grant.current)
    }

    func testResetDoesNotAuthorizeExternalReplacementOrRewriteDamagedRegistration() throws {
        let store = try makeStore()
        let file = store.paths.accountDesktopAppsFile(id)
        let disk = store.paths.disk(id)
        let old = try Data(contentsOf: file)
        store.diskCheckpoint = { step in
            if step == "reset.installEFI" {
                do { try Data("other".utf8).write(to: disk, options: .atomic) }
                catch { XCTFail("replacement failed") }
            }
        }
        XCTAssertThrowsError(try store.reset(id))
        XCTAssertTrue(store.transactionPending(id))
        XCTAssertEqual(try Data(contentsOf: file), old)
        XCTAssertNil(inspect(store).matchedRecord)
        let damaged = Data("damaged".utf8)
        try overwrite(file, with: damaged)
        let (fresh, recovery) = relaunch(store)
        XCTAssertEqual(recovery.resetRecovered, [id])
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        XCTAssertEqual(inspect(fresh), .unreadable)
    }

    func testResetRegistrationWriteFailureKeepsCommitForReplay() throws {
        let store = try makeStore()
        let old = try XCTUnwrap(inspect(store).matchedRecord)
        let directory = store.paths.accountDir(id)
        defer { _ = chmod(directory.path, 0o700) }
        store.diskCheckpoint = { step in
            if step == "reset.installEFI" { XCTAssertEqual(chmod(directory.path, 0o500), 0) }
        }
        XCTAssertThrowsError(try store.reset(id))
        XCTAssertTrue(store.transactionPending(id))
        XCTAssertEqual(chmod(directory.path, 0o700), 0)
        XCTAssertEqual(inspect(store), .diskMismatch(old))
        try renumberRegistration(store.paths.accountDesktopAppsFile(id))
        let (fresh, recovery) = relaunch(store)
        XCTAssertEqual(recovery.resetRecovered, [id])
        let replacement = try XCTUnwrap(inspect(fresh).matchedRecord)
        XCTAssertEqual(replacement.accountInstance, old.accountInstance)
        XCTAssertNotEqual(replacement.disk, old.disk)
        XCTAssertTrue(replacement.neverAdmitted)
        XCTAssertFalse(fresh.transactionPending(id))
        XCTAssertTrue(relaunch(fresh).1.resetRecovered.isEmpty)
        XCTAssertEqual(inspect(fresh), .matched(replacement))
    }

    func testResetCleanupFinishesAfterDeviceRenumbering() throws {
        let store = try makeStore()
        try interruptResetCleanup(store)
        try edit(journalFile(store)) { fields in
            var settlement = try XCTUnwrap(fields["settlement"] as? [String: Any])
            settlement["disk"] = try renumber(settlement["disk"])
            settlement["efi"] = try renumber(settlement["efi"])
            fields["settlement"] = settlement
        }
        let (fresh, recovery) = relaunch(store)
        XCTAssertEqual(recovery.resetRecovered, [id], "\(recovery.resetFailed)")
        XCTAssertFalse(fresh.transactionPending(id))
    }

    func testResetCleanupStaysPendingWithoutMatchingVolumeEvidence() throws {
        for volume in [nil, otherVolume] {
            let store = try makeStore()
            try interruptResetCleanup(store)
            try edit(journalFile(store)) { fields in
                var settlement = try XCTUnwrap(fields["settlement"] as? [String: Any])
                for name in ["disk", "efi"] {
                    var media = try renumber(settlement[name])
                    media["volume"] = volume
                    settlement[name] = media
                }
                fields["settlement"] = settlement
            }
            let (fresh, recovery) = relaunch(store)
            XCTAssertTrue(recovery.resetRecovered.isEmpty)
            XCTAssertTrue(fresh.transactionPending(id))
            XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), original)
            try FileManager.default.removeItem(at: store.paths.root)
        }
    }

    func testInterruptedUpgradeStaysPendingWithoutMatchingVolumeEvidence() throws {
        for volume in [nil, otherVolume] {
            let store = try makeStore()
            let permit = try XCTUnwrap(store.reserve(.desktopApps, for: id))
            let backup = try store.beginUpgrade(permit, target: target).appendingPathComponent("backup.raw")
            let live = try DesktopDiskIdentity(disk: store.paths.disk(id))
            try renumberUpgrade(store) { $0["volume"] = volume }
            let (fresh, _) = relaunch(store)
            XCTAssertTrue(fresh.transactionPending(id))
            XCTAssertEqual(try DesktopDiskIdentity(disk: store.paths.disk(id)), live)
            XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
            try FileManager.default.removeItem(at: store.paths.root)
        }
    }
}

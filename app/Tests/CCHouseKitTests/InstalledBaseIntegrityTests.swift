import CCHCore
import CryptoKit
import XCTest
@testable import CCHouseKit

final class InstalledBaseIntegrityTests: XCTestCase {
    private let id = AccountID("existing")!

    private func fixture() throws -> (AccountStore, URL) {
        let work = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-base-integrity-\(UUID())")
        addTeardownBlock { try FileManager.default.removeItem(at: work) }
        let store = AccountStore(paths: CCHPaths(root: work.appendingPathComponent("home")))
        try store.prepareDirectories()
        return (store, work)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func install(_ store: AccountStore, in work: URL, version: String, disk: String, efi: String) throws -> String {
        let src = work.appendingPathComponent(version)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: false)
        let diskData = Data(disk.utf8), efiData = Data(efi.utf8)
        try diskData.write(to: src.appendingPathComponent(BaseInstaller.diskName))
        try efiData.write(to: src.appendingPathComponent(BaseInstaller.efiName))
        let manifest: [String: Any] = [
            "version": version, "capabilities": BaseManifest.required.map(\.rawValue),
            "disk": ["sha256": sha256(diskData), "size_bytes": diskData.count],
            "efi": ["sha256": sha256(efiData)],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: src.appendingPathComponent(BaseInstaller.manifestName))
        let archive = src.appendingPathExtension("tar")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cf", archive.path, "-C", src.path,
                         BaseInstaller.diskName, BaseInstaller.efiName, BaseInstaller.manifestName]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)
        let pin = sha256(try Data(contentsOf: archive))
        _ = try BaseInstaller(store: store).installArchive(archive, expectedSHA256: pin) { _ in }
        return pin
    }

    private func create(_ id: AccountID, in store: AccountStore) throws -> AccountConfig {
        try store.create(id: id, displayName: "Integrity fixture", tier: .light, network: .offline,
                         node: nil, secret: nil, probe: nil)
    }

    private func seedAccount(in store: AccountStore, work: URL) throws -> [URL: Data] {
        _ = try install(store, in: work, version: "13.20260101.1200", disk: "raw-original", efi: "efi-original")
        _ = try create(id, in: store)
        let paths = store.paths
        try Data("old account login and data".utf8).write(to: paths.disk(id))
        try Data("old account nvram".utf8).write(to: paths.efi(id))
        return try [paths.disk(id), paths.efi(id), paths.configFile(id)].reduce(into: [:]) {
            $0[$1] = try Data(contentsOf: $1)
        }
    }

    private func assertAccountPreserved(in store: AccountStore, files: [URL: Data]) throws {
        for (file, before) in files {
            XCTAssertEqual(try Data(contentsOf: file), before, file.lastPathComponent)
        }
        XCTAssertFalse(store.resetPending(id))
        XCTAssertNil(store.upgradeState(id))
        XCTAssertNoThrow(try store.load(id))
        let runFiles = try FileManager.default.contentsOfDirectory(atPath: store.paths.runDir.path)
        XCTAssertFalse(runFiles.contains { $0.hasPrefix(BaseInstaller.stagingPrefix) })
    }

    private func writeSameSize(_ bytes: Data, to file: URL) throws {
        let before = try Data(contentsOf: file)
        XCTAssertEqual(before.count, bytes.count)
        XCTAssertNotEqual(before, bytes)
        try bytes.write(to: file)
    }

    @MainActor
    func testNewAccountWizardOpensRuntimeRepairForDamagedInstalledBase() async throws {
        let (store, work) = try fixture()
        let oldFiles = try seedAccount(in: store, work: work)
        let version = "13.20260102.1200"
        let pin = try install(store, in: work, version: version, disk: "good raw", efi: "good EFI")
        try writeSameSize(Data("bad! raw".utf8), to: store.paths.baseDisk)
        // Keep the repair test on the local archive origin even when installation completes.
        try ClaudeCacheStorage.prepareVersions(in: store.paths)
        let claude = ClaudeCacheStorage.directory(for: "1.0.0", in: store.paths)
        try FileOps.writeAtomically(Data("fixture".utf8), to: claude.appendingPathComponent("claude"), mode: 0o755)
        try FileOps.writeAtomically(Data("1.0.0\n".utf8), to: store.paths.claudeCurrentFile)
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        model.newAccount()
        let wizard = NodeWizard(model: model, kind: .new, prefill: nil)
        wizard.netMode = .offline
        wizard.name = "Repair fixture"
        let proposed = try XCTUnwrap(wizard.accountID)
        wizard.createWithoutNode()
        let deadline = ContinuousClock.now + .seconds(5)
        while case .building = wizard.phase, model.sheet?.id != AppModel.Sheet.baseSetup.id, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.sheet?.id, AppModel.Sheet.baseSetup.id)
        guard case .failed(let message, _) = model.baseSetup.state else { return XCTFail("Repair details are absent") }
        XCTAssertTrue(message.contains("重新安装"))
        XCTAssertTrue(model.baseSetup.installedMediaNeedsRepair)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.accountDir(proposed).path))
        try assertAccountPreserved(in: store, files: oldFiles)
        model.sheet = nil
        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: model.baseSetup.phase, baseAvailable: model.baseAvailable,
                                                    baseNeedsSetup: model.baseNeedsSetup,
                                                    installedMediaNeedsRepair: model.baseSetup.installedMediaNeedsRepair), "修复")
        model.sheet = .baseSetup

        // Reinstall the same pinned version via the panel's download action.
        let archive = try Data(contentsOf: work.appendingPathComponent(version).appendingPathExtension("tar"))
        let origin = try RangeOrigin(body: archive, head: archive.count, afterHead: .stall)
        defer { origin.stop() }
        model.baseSetup.configureOfficialSourceForTesting(url: origin.url, sha256: pin, allowLoopbackHTTP: true)
        model.baseSetup.startDownload()
        XCTAssertTrue(model.baseSetup.isWorking)
        let repairDeadline = ContinuousClock.now + .seconds(15)
        while model.baseSetup.isWorking, ContinuousClock.now < repairDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.baseSetup.installedMediaNeedsRepair)
        XCTAssertEqual(model.baseSetup.state, .idle)
        XCTAssertEqual(origin.requests.map(\.sent), [archive.count])
        XCTAssertEqual(try Data(contentsOf: store.paths.baseDisk), Data("good raw".utf8))
        XCTAssertEqual(store.baseArchiveSHA256, pin)
        try assertAccountPreserved(in: store, files: oldFiles)
    }

    @MainActor
    func testResetCommitsTheVerifiedSnapshotAfterAnotherBaseIsInstalled() async throws {
        let (store, work) = try fixture()
        _ = try seedAccount(in: store, work: work)
        let captured = "13.20260102.1200"
        _ = try install(store, in: work, version: captured, disk: "verified raw", efi: "verified EFI")
        let owner = try XCTUnwrap(store.reserve(.reset, for: id))
        defer { store.release(owner) }
        let replacement = "13.20260103.1200"
        let config = try await store.resetAwaitingMedia(id, owner: owner) {
            _ = try install(store, in: work, version: replacement, disk: "replacement raw", efi: "replacement EFI")
        }
        XCTAssertEqual(config.baseVersion, captured)
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), Data("verified raw".utf8))
        XCTAssertEqual(try Data(contentsOf: store.paths.efi(id)), Data("verified EFI".utf8))
        XCTAssertEqual(try Data(contentsOf: store.paths.baseDisk), Data("replacement raw".utf8))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: store.paths.runDir.path).contains {
            $0.hasPrefix(BaseInstaller.stagingPrefix)
        })
        XCTAssertFalse(store.transactionPending(id))
    }

    func testCreateRejectsInstalledRawCorruptionWithArchivePinIntact() throws {
        let (store, work) = try fixture()
        let oldFiles = try seedAccount(in: store, work: work)
        let pin = try install(store, in: work, version: "13.20260102.1200", disk: "good raw", efi: "good EFI")
        try writeSameSize(Data("bad! raw".utf8), to: store.paths.baseDisk)
        XCTAssertEqual(store.baseArchiveSHA256, pin)

        let newID = AccountID("new")!
        let accounts = try FileManager.default.contentsOfDirectory(atPath: store.paths.accountsDir.path)
        XCTAssertThrowsError(try create(newID, in: store)) { error in
            XCTAssertTrue(String(describing: error).contains("磁盘校验失败"), "\(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.paths.accountsDir.path).sorted(), accounts.sorted())
        try assertAccountPreserved(in: store, files: oldFiles)
    }

    @MainActor
    func testResetRejectsInstalledEFIFromAnotherVerifiedArchive() async throws {
        let (store, work) = try fixture()
        let oldFiles = try seedAccount(in: store, work: work)
        let pin = try install(store, in: work, version: "13.20260102.1200", disk: "other raw", efi: "efi-replaced")
        try writeSameSize(Data("efi-original".utf8), to: store.paths.baseEFI)
        XCTAssertEqual(store.baseArchiveSHA256, pin)

        let runtime = AccountRuntime(config: try store.load(id), store: store)
        let owner = try XCTUnwrap(runtime.beginOperation(.reset))
        defer { runtime.finishOperation(owner) }
        do {
            try await runtime.resetDisks(owner: owner)
            XCTFail("Reset must refuse the mismatched EFI")
        } catch {
            XCTAssertTrue(String(describing: error).contains("EFI 校验失败"), "\(error)")
        }
        try assertAccountPreserved(in: store, files: oldFiles)
    }

    @MainActor
    func testUpgradeRejectsInstalledRawCorruptedAfterTargetConfirmed() async throws {
        let (store, work) = try fixture()
        let oldFiles = try seedAccount(in: store, work: work)
        let pin = try install(store, in: work, version: "13.20260102.1200", disk: "upgrade raw", efi: "upgrade EFI")
        let target = try store.upgradeTarget(for: id)
        try writeSameSize(Data("damaged raw".utf8), to: store.paths.baseDisk)
        XCTAssertEqual(store.baseArchiveSHA256, pin)

        let owner = try XCTUnwrap(store.reserve(.upgrade, for: id))
        defer { store.release(owner) }
        do {
            try await store.beginUpgradeAwaitingMedia(id, confirmedTarget: target, owner: owner)
            XCTFail("Upgrade must refuse the damaged raw")
        } catch {
            XCTAssertTrue(String(describing: error).contains("磁盘校验失败"), "\(error)")
        }
        try assertAccountPreserved(in: store, files: oldFiles)
    }

    @MainActor
    func testResetRechecksCancellationAndReplacedPermitAfterVerification() async throws {
        for cancel in [true, false] {
            let (store, work) = try fixture()
            let oldFiles = try seedAccount(in: store, work: work)
            _ = try install(store, in: work, version: "13.20260102.1200", disk: "fresh raw", efi: "fresh EFI")
            let owner = try XCTUnwrap(store.reserve(.reset, for: id))
            var replacement: AccountTxn.Permit?
            let task = Task {
                try await store.resetAwaitingMedia(id, owner: owner) {
                    if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                    else {
                        store.release(owner)
                        replacement = try XCTUnwrap(store.reserve(.reset, for: id))
                    }
                }
            }
            do {
                _ = try await task.value
                XCTFail("Reset must check its authority again before publishing")
            } catch is CancellationError {
                XCTAssertTrue(cancel)
            } catch AccountStore.StoreError.transactionPending(let account) {
                XCTAssertFalse(cancel)
                XCTAssertEqual(account, id)
            } catch {
                XCTFail("Unexpected reset error: \(error)")
            }
            store.release(owner)
            if !cancel {
                let replacement = try XCTUnwrap(replacement)
                XCTAssertNotEqual(owner, replacement)
                XCTAssertEqual(store.state(of: id), .operating(replacement))
                store.release(replacement)
            }
            try assertAccountPreserved(in: store, files: oldFiles)
            XCTAssertFalse(store.transactionPending(id))
        }
    }
}

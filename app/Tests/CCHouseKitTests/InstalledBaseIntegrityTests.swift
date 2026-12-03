import CCHCore
import CryptoKit
import XCTest
@testable import CCHouseKit

final class InstalledBaseIntegrityTests: XCTestCase {
    private let id = AccountID("existing")!

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CCH_ISSUE46_COPY_REGRESSION"] == "1",
                          "Set CCH_ISSUE46_COPY_REGRESSION=1 to run the AccountStore copy regressions pending #66 integration")
    }

    private func fixture() throws -> (AccountStore, URL) {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("cch-base-integrity-\(UUID())")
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
    }

    private func writeSameSize(_ bytes: Data, to file: URL) throws {
        let before = try Data(contentsOf: file)
        XCTAssertEqual(before.count, bytes.count)
        XCTAssertNotEqual(before, bytes)
        try bytes.write(to: file)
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

    func testResetRejectsInstalledEFIFromAnotherVerifiedArchive() throws {
        let (store, work) = try fixture()
        let oldFiles = try seedAccount(in: store, work: work)
        let pin = try install(store, in: work, version: "13.20260102.1200", disk: "other raw", efi: "efi-replaced")
        try writeSameSize(Data("efi-original".utf8), to: store.paths.baseEFI)
        XCTAssertEqual(store.baseArchiveSHA256, pin)

        XCTAssertThrowsError(try store.reset(id)) { error in
            XCTAssertTrue(String(describing: error).contains("EFI 校验失败"), "\(error)")
        }
        try assertAccountPreserved(in: store, files: oldFiles)
    }

    func testUpgradeRejectsInstalledRawCorruptedAfterTargetConfirmed() throws {
        let (store, work) = try fixture()
        let oldFiles = try seedAccount(in: store, work: work)
        let pin = try install(store, in: work, version: "13.20260102.1200", disk: "upgrade raw", efi: "upgrade EFI")
        let target = try store.upgradeTarget(for: id)
        try writeSameSize(Data("damaged raw".utf8), to: store.paths.baseDisk)
        XCTAssertEqual(store.baseArchiveSHA256, pin)

        XCTAssertThrowsError(try store.beginUpgrade(id, confirmedTarget: target)) { error in
            XCTAssertTrue(String(describing: error).contains("磁盘校验失败"), "\(error)")
        }
        try assertAccountPreserved(in: store, files: oldFiles)
    }
}

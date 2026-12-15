import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

final class BackupLinkStoreSecurityTests: XCTestCase {
    private var root: URL!
    private var paths: CCHPaths!
    private var store: BackupLinkStore!
    private let id = AccountID("sec01")!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-backuplink-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        paths = CCHPaths(root: root)
        store = BackupLinkStore(paths: paths)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func sampleRecord(machineID: String = "MACH-SEC-1") -> BackupLinkRecord {
        BackupLinkRecord(
            accountMachineIDB64: machineID,
            active: .init(
                linkID: "LinkSecTest1234567890",
                url: "https://cchouse.app/b/LinkSecTest1234567890",
                revokeToken: "rev_sec_token_01",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                expiresAt: Date(timeIntervalSince1970: 1_900_000_000)
            ),
            activationPending: nil
        )
    }

    private func fileMode(_ url: URL) -> mode_t {
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0)
        return st.st_mode & 0o7777
    }

    func testWriteRawEnforcesPrivatePermissionsOnSecretsAndBackupLinksDirs() throws {
        let rec = sampleRecord()
        try store.writeRaw(rec, for: id)
        XCTAssertEqual(fileMode(paths.secretsDir), 0o700)
        XCTAssertEqual(fileMode(paths.backupLinkSecretsDir), 0o700)
        XCTAssertEqual(fileMode(paths.backupLinkSecret(id)), 0o600)
        XCTAssertEqual(store.read(id), .loaded(rec))
    }

    func testReadRejectsLooseModeHardlinkAndOversizedRecord() throws {
        let rec = sampleRecord()
        try store.writeRaw(rec, for: id)
        let secretURL = paths.backupLinkSecret(id)

        chmod(secretURL.path, 0o644)
        XCTAssertEqual(store.read(id), .unreadable)

        chmod(secretURL.path, 0o700)
        XCTAssertEqual(store.read(id), .unreadable)

        chmod(secretURL.path, 0o600)
        XCTAssertEqual(store.read(id), .loaded(rec))

        let hardlink = root.appendingPathComponent("hardlink-backup.json")
        XCTAssertEqual(link(secretURL.path, hardlink.path), 0)
        XCTAssertEqual(store.read(id), .unreadable)
        unlink(hardlink.path)
        XCTAssertEqual(store.read(id), .loaded(rec))

        let huge = Data(repeating: UInt8(ascii: " "), count: 70_000)
        try FileOps.writeAtomically(huge, to: secretURL, mode: 0o600)
        XCTAssertEqual(store.read(id), .unreadable)
    }

    func testReadAndWriteRejectSymlinkedAndLooseDirectories() throws {
        let rec = sampleRecord()
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        let outsideLinks = outside.appendingPathComponent("backup-links", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideLinks, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(outside.path, 0o700)
        chmod(outsideLinks.path, 0o700)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let decoy = outsideLinks.appendingPathComponent("\(id.rawValue).json")
        try FileOps.writeAtomically(enc.encode(rec), to: decoy, mode: 0o600)

        // 1. Symlink at secrets/
        try FileManager.default.createSymbolicLink(atPath: paths.secretsDir.path, withDestinationPath: outside.path)
        XCTAssertEqual(store.read(id), .unreadable)
        XCTAssertThrowsError(try store.writeRaw(rec, for: id))
        XCTAssertThrowsError(try store.deleteIfMatches(id, machineIdB64: rec.accountMachineIDB64))
        try FileManager.default.removeItem(at: paths.secretsDir)

        // 2. Real secrets/ (0700), symlink at secrets/backup-links/
        try FileManager.default.createDirectory(at: paths.secretsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(paths.secretsDir.path, 0o700)
        try FileManager.default.createSymbolicLink(atPath: paths.backupLinkSecretsDir.path, withDestinationPath: outsideLinks.path)
        XCTAssertEqual(store.read(id), .unreadable)
        XCTAssertThrowsError(try store.writeRaw(rec, for: id))
        try FileManager.default.removeItem(at: paths.backupLinkSecretsDir)

        // 3. Real directories, loose mode 0755 on backup-links/ and secrets/
        try store.writeRaw(rec, for: id)
        XCTAssertEqual(store.read(id), .loaded(rec))

        chmod(paths.backupLinkSecretsDir.path, 0o755)
        XCTAssertEqual(store.read(id), .unreadable)
        XCTAssertThrowsError(try store.writeRaw(rec, for: id))
        chmod(paths.backupLinkSecretsDir.path, 0o700)

        chmod(paths.secretsDir.path, 0o755)
        XCTAssertEqual(store.read(id), .unreadable)
        XCTAssertThrowsError(try store.writeRaw(rec, for: id))
        chmod(paths.secretsDir.path, 0o700)

        XCTAssertEqual(store.read(id), .loaded(rec))
    }

    func testDeleteIfMatchesRejectsLoosePermissionsAndSymlink() throws {
        let rec = sampleRecord()
        try store.writeRaw(rec, for: id)
        let secretURL = paths.backupLinkSecret(id)

        chmod(secretURL.path, 0o644)
        XCTAssertThrowsError(try store.deleteIfMatches(id, machineIdB64: rec.accountMachineIDB64))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secretURL.path))

        chmod(secretURL.path, 0o600)
        try store.deleteIfMatches(id, machineIdB64: rec.accountMachineIDB64)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secretURL.path))
    }
}

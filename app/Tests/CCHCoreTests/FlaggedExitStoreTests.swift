import CCHCore
import Darwin
import XCTest

final class FlaggedExitStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cch-flagged-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testSaveReloadPermissionsAndIPv6Canonicalization() throws {
        let paths = CCHPaths(root: root)
        let store = FlaggedExitStore(paths: paths)
        let t1 = ISO8601DateFormatter().date(from: "2026-12-15T10:00:00Z")!
        let t2 = ISO8601DateFormatter().date(from: "2026-12-16T11:00:00Z")!

        let r1 = try store.flag(ip: " 198.51.100.42 ", reason: .kyc, note: " 触发短信验证 ", envName: " 工作环境 ", at: t1)
        XCTAssertEqual(r1.ip, "198.51.100.42")
        XCTAssertEqual(r1.note, "触发短信验证")
        XCTAssertEqual(r1.lastEnvName, "工作环境")

        let r2 = try store.flag(ip: "2001:0DB8:0000:0000::0001", reason: .banned, note: "   ", envName: nil, at: t2)
        XCTAssertEqual(r2.ip, "2001:db8::1")
        XCTAssertNil(r2.note)

        // Verify strict 0600 file permissions.
        var st = stat()
        XCTAssertEqual(lstat(paths.flaggedExitsFile.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        // Reload in a fresh store instance.
        let reloaded = FlaggedExitStore(paths: paths)
        XCTAssertEqual(reloaded.record(for: "198.51.100.42"), r1)
        XCTAssertEqual(reloaded.record(for: "2001:0db8::1"), r2)
        XCTAssertEqual(reloaded.allRecords().map(\.ip), ["2001:db8::1", "198.51.100.42"])
    }

    func testRejectsInvalidIPStrings() {
        let store = FlaggedExitStore(paths: CCHPaths(root: root))
        for bad in ["", "   ", "example.com", "999.0.0.1", "01.2.3.4", "socks5://198.51.100.1:1080", "fe80::1%en0", "[2001:db8::1]"] {
            XCTAssertThrowsError(try store.flag(ip: bad, reason: .kyc), "must reject \(bad)") { error in
                XCTAssertEqual(error as? FlaggedExitStoreError, .invalidIP(bad))
            }
        }
    }

    func testUnflagRemovesRecordAndPersists() throws {
        let paths = CCHPaths(root: root)
        let store = FlaggedExitStore(paths: paths)
        try store.flag(ip: "203.0.113.10", reason: .banned)
        XCTAssertNotNil(store.record(for: "203.0.113.10"))

        XCTAssertFalse(try store.unflag(ip: "203.0.113.99"))
        XCTAssertTrue(try store.unflag(ip: "203.0.113.10"))
        XCTAssertNil(store.record(for: "203.0.113.10"))

        let reloaded = FlaggedExitStore(paths: paths)
        XCTAssertNil(reloaded.record(for: "203.0.113.10"))
        XCTAssertTrue(reloaded.allRecords().isEmpty)
    }

    func testCorruptFileIsPreservedAndFallsBackToEmpty() throws {
        let paths = CCHPaths(root: root)
        let badPayload = Data("{not valid json".utf8)
        try badPayload.write(to: paths.flaggedExitsFile)

        let store = FlaggedExitStore(paths: paths)
        XCTAssertTrue(store.allRecords().isEmpty)
        let firstBackup = try XCTUnwrap(store.lastCorruptionBackup)
        XCTAssertEqual(firstBackup.lastPathComponent, "flagged-exits.json.corrupt")
        XCTAssertEqual(try Data(contentsOf: firstBackup), badPayload)

        var st = stat()
        XCTAssertEqual(lstat(firstBackup.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        // Second corruption creates a unique suffix without clobbering the first backup.
        let secondBad = Data("{\"version\": 999, \"records\": {}}".utf8)
        try secondBad.write(to: paths.flaggedExitsFile)
        let secondStore = FlaggedExitStore(paths: paths)
        XCTAssertTrue(secondStore.allRecords().isEmpty)
        let secondBackup = try XCTUnwrap(secondStore.lastCorruptionBackup)
        XCTAssertNotEqual(secondBackup, firstBackup)
        XCTAssertTrue(secondBackup.lastPathComponent.hasPrefix("flagged-exits.json.corrupt-"))
        XCTAssertEqual(try Data(contentsOf: secondBackup), secondBad)
        XCTAssertEqual(try Data(contentsOf: firstBackup), badPayload)
    }

    func testPersistenceSurvivesEnvironmentDirectoryDeletionAndContainsOnlyAllowedFields() throws {
        let paths = CCHPaths(root: root)
        try DataLayout.prepare(paths.root)
        let envID = AccountID("env01")!
        let envDir = paths.accountDir(envID)
        try FileManager.default.createDirectory(at: envDir, withIntermediateDirectories: true)

        let store = FlaggedExitStore(paths: paths)
        try store.flag(ip: "198.51.100.99", reason: .banned, note: "风控封号", envName: "一号环境")

        // Delete the environment directory completely.
        try FileManager.default.removeItem(at: envDir)

        let reloaded = FlaggedExitStore(paths: paths)
        let record = try XCTUnwrap(reloaded.record(for: "198.51.100.99"))
        XCTAssertEqual(record.reason, .banned)
        XCTAssertEqual(record.lastEnvName, "一号环境")

        // Inspect raw JSON to confirm only non-secret schema fields are persisted.
        let raw = try Data(contentsOf: paths.flaggedExitsFile)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let records = try XCTUnwrap(obj["records"] as? [String: [String: Any]])
        let entry = try XCTUnwrap(records["198.51.100.99"])
        let allowedKeys: Set<String> = ["ip", "reason", "flaggedAt", "note", "lastEnvName"]
        XCTAssertTrue(Set(entry.keys).isSubset(of: allowedKeys))
        let text = String(decoding: raw, as: UTF8.self)
        XCTAssertFalse(text.contains("socks5://"))
        XCTAssertFalse(text.contains("vless://"))
        XCTAssertFalse(text.contains("@"))
    }
}

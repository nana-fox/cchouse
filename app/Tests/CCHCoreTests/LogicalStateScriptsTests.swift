import CryptoKit
import Foundation
import XCTest
@testable import CCHCore

final class LogicalStateScriptsTests: XCTestCase {
    private var tmpRoot: URL!
    private var guestHome: URL!
    private var shareDir: URL!

    override func setUpWithError() throws {
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-state-tests-\(UUID().uuidString)", isDirectory: true)
        guestHome = tmpRoot.appendingPathComponent("home", isDirectory: true)
        shareDir = tmpRoot.appendingPathComponent("share", isDirectory: true)
        try FileManager.default.createDirectory(at: guestHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tmpRoot {
            try? FileManager.default.removeItem(at: tmpRoot)
        }
    }

    @discardableResult
    private func runShell(_ cmd: [String], home: URL? = nil) throws -> (code: Int32, stdout: String, stderr: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cmd[0])
        p.arguments = Array(cmd.dropFirst())
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = (home ?? guestHome).path
        p.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        try p.run()
        p.waitUntilExit()
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (p.terminationStatus, out, err)
    }

    private func runPython(_ script: String, args: [String] = []) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", "-c", script] + args
        let errPipe = Pipe()
        p.standardError = errPipe
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTFail("python helper failed (\(p.terminationStatus)): \(err)")
        }
    }

    private func tarEntries(at archive: URL) throws -> [String] {
        let res = try runShell(["/usr/bin/tar", "-tzf", archive.path])
        XCTAssertEqual(res.code, 0, res.stderr)
        return res.stdout.split(separator: "\n").map(String.init)
    }

    private func checkManifest(claude: Bool, browser: Bool) throws {
        func record(_ name: String, present: Bool) throws -> String {
            let url = shareDir.appendingPathComponent(name)
            XCTAssertEqual(FileManager.default.fileExists(atPath: url.path), present)
            guard present else { return "-\n" }
            let data = try Data(contentsOf: url)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return "\(data.count) \(digest)\n"
        }
        let expected = try record(LogicalStateScripts.claudeArchiveName, present: claude)
            + record(LogicalStateScripts.browserArchiveName, present: browser)
        XCTAssertEqual(try Data(contentsOf: shareDir.appendingPathComponent("archives.manifest")), Data(expected.utf8))
    }

    func testRoundTripWithWALSQLiteAndClaudeState() throws {
        let claudeDir = guestHome.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        let claudeJSON = Data(#"{"oauthAccount":{"accountUuid":"00000000-0000-4000-8000-000000000001"}}"#.utf8)
        let credsJSON = Data(#"{"claudeAiOauth":{"accessToken":"placeholder-token-value"}}"#.utf8)
        try claudeJSON.write(to: guestHome.appendingPathComponent(".claude.json"))
        try credsJSON.write(to: claudeDir.appendingPathComponent(".credentials.json"))

        let prof = guestHome.appendingPathComponent(".config/chromium", isDirectory: true)
        let netDir = prof.appendingPathComponent("Default/Network", isDirectory: true)
        let storageDir = prof.appendingPathComponent("Default/Local Storage/leveldb", isDirectory: true)
        let cacheDir = prof.appendingPathComponent("Default/Cache/Cache_Data", isDirectory: true)
        try FileManager.default.createDirectory(at: netDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        try Data("{\"os_crypt\":{}}".utf8).write(to: prof.appendingPathComponent("Local State"))
        try Data("leveldb-bytes".utf8).write(to: storageDir.appendingPathComponent("000001.ldb"))
        try Data("throwaway-cache".utf8).write(to: cacheDir.appendingPathComponent("blob"))
        try Data("stale-lock".utf8).write(to: prof.appendingPathComponent("SingletonLock"))

        let cookiesDB = netDir.appendingPathComponent("Cookies")
        try runPython("""
        import sqlite3, sys
        con = sqlite3.connect(sys.argv[1])
        con.execute("PRAGMA journal_mode=WAL")
        con.execute("CREATE TABLE cookies (host_key TEXT, name TEXT, encrypted_value BLOB)")
        con.execute("INSERT INTO cookies VALUES ('.example.com', 'sid', ?)", (b'v10cipherbytes',))
        con.commit()
        # Keep a WAL transaction checkpointed/uncheckpointed alongside the DB file.
        con.execute("INSERT INTO cookies VALUES ('.example.org', 'auth', ?)", (b'v10morebytes',))
        con.commit()
        con.close()
        """, args: [cookiesDB.path])

        let bRes = try runShell(LogicalStateScripts.backup(dir: shareDir.path))
        XCTAssertEqual(bRes.code, 0, bRes.stderr)
        try checkManifest(claude: true, browser: true)

        let claudeArchive = shareDir.appendingPathComponent(LogicalStateScripts.claudeArchiveName)
        let browserArchive = shareDir.appendingPathComponent(LogicalStateScripts.browserArchiveName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: claudeArchive.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: browserArchive.path))

        let entries = try tarEntries(at: browserArchive)
        XCTAssertFalse(entries.contains { $0.contains("Cookies-wal") || $0.contains("Cookies-shm") || $0.contains("Cookies-journal") })
        XCTAssertFalse(entries.contains { $0.contains("Singleton") || $0.contains("Cache") })
        XCTAssertTrue(entries.contains { $0.hasSuffix("Default/Network/Cookies") })
        XCTAssertTrue(entries.contains { $0.hasSuffix("Default/Local Storage/leveldb/000001.ldb") })

        // Restore into a completely fresh home directory.
        let newHome = tmpRoot.appendingPathComponent("restored-home", isDirectory: true)
        try FileManager.default.createDirectory(at: newHome, withIntermediateDirectories: true)
        let rRes = try runShell(LogicalStateScripts.restore(dir: shareDir.path), home: newHome)
        XCTAssertEqual(rRes.code, 0, rRes.stderr)

        XCTAssertEqual(try Data(contentsOf: newHome.appendingPathComponent(".claude.json")), claudeJSON)
        XCTAssertEqual(try Data(contentsOf: newHome.appendingPathComponent(".claude/.credentials.json")), credsJSON)
        XCTAssertTrue(FileManager.default.fileExists(atPath: newHome.appendingPathComponent(".config/chromium/Default/Network/Cookies").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: newHome.appendingPathComponent(".config/chromium/SingletonLock").path))

        let restoredCookies = newHome.appendingPathComponent(".config/chromium/Default/Network/Cookies")
        try runPython("""
        import sqlite3, sys
        con = sqlite3.connect(sys.argv[1])
        rows = sorted(con.execute("SELECT host_key, name, encrypted_value FROM cookies").fetchall())
        assert len(rows) == 2, rows
        assert rows[0][0] == '.example.com' and rows[1][0] == '.example.org'
        con.close()
        """, args: [restoredCookies.path])
    }

    func testBackupManifestDistinguishesMissingAndSingleArchives() throws {
        func check(claude: Bool, browser: Bool, code: Int32 = 0, includeBrowser: Bool = true) throws {
            let result = try runShell(LogicalStateScripts.backup(dir: shareDir.path, includeBrowser: includeBrowser))
            XCTAssertEqual(result.code, code, result.stderr)
            try checkManifest(claude: claude, browser: browser)
        }
        try check(claude: false, browser: false, code: LogicalStateScripts.nothingToKeep)
        let profile = guestHome.appendingPathComponent(".config/chromium")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: profile.appendingPathComponent("Local State"))
        try check(claude: false, browser: true)
        try FileManager.default.removeItem(at: shareDir.appendingPathComponent(LogicalStateScripts.browserArchiveName))
        try Data("{}".utf8).write(to: guestHome.appendingPathComponent(".claude.json"))
        try check(claude: true, browser: false, includeBrowser: false)
    }

    func testUnportableV11KeyringRowIsRejected() throws {
        let netDir = guestHome.appendingPathComponent(".config/chromium/Default/Network", isDirectory: true)
        try FileManager.default.createDirectory(at: netDir, withIntermediateDirectories: true)
        let cookiesDB = netDir.appendingPathComponent("Cookies")
        try runPython("""
        import sqlite3, sys
        con = sqlite3.connect(sys.argv[1])
        con.execute("CREATE TABLE cookies (host_key TEXT, name TEXT, encrypted_value BLOB)")
        con.execute("INSERT INTO cookies VALUES ('.example.com', 'sid', ?)", (b'v11keyringlocked',))
        con.commit()
        con.close()
        """, args: [cookiesDB.path])

        let res = try runShell(LogicalStateScripts.backup(dir: shareDir.path))
        XCTAssertEqual(res.code, LogicalStateScripts.unportableKeyring)
    }

    func testUnsafeSymlinkAndCorruptSQLiteRejected() throws {
        // Symlink .claude.json -> unsafeSource
        let target = tmpRoot.appendingPathComponent("outside.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(
            at: guestHome.appendingPathComponent(".claude.json"),
            withDestinationURL: target
        )
        let symRes = try runShell(LogicalStateScripts.backup(dir: shareDir.path))
        XCTAssertEqual(symRes.code, LogicalStateScripts.unsafeSource)

        // Corrupt Cookies SQLite -> verifyFailed
        try FileManager.default.removeItem(at: guestHome.appendingPathComponent(".claude.json"))
        let netDir = guestHome.appendingPathComponent(".config/chromium/Default/Network", isDirectory: true)
        try FileManager.default.createDirectory(at: netDir, withIntermediateDirectories: true)
        try Data("not-a-sqlite-database".utf8).write(to: netDir.appendingPathComponent("Cookies"))
        let badDBRes = try runShell(LogicalStateScripts.backup(dir: shareDir.path))
        XCTAssertEqual(badDBRes.code, LogicalStateScripts.verifyFailed)
    }

    func testMaliciousTarArchivesAreRejectedBeforeExtraction() throws {
        let maliciousTargets = tmpRoot.appendingPathComponent("malicious-home", isDirectory: true)
        try FileManager.default.createDirectory(at: maliciousTargets, withIntermediateDirectories: true)

        // 1. Symlink entry
        let symTgz = shareDir.appendingPathComponent(LogicalStateScripts.claudeArchiveName)
        try runPython("""
        import io, tarfile, sys
        with tarfile.open(sys.argv[1], "w:gz") as tf:
            ti = tarfile.TarInfo(".claude.json")
            ti.type = tarfile.SYMTYPE
            ti.linkname = "/etc/passwd"
            tf.addfile(ti)
        """, args: [symTgz.path])
        let r1 = try runShell(LogicalStateScripts.restore(dir: shareDir.path, restoreBrowser: false), home: maliciousTargets)
        XCTAssertEqual(r1.code, LogicalStateScripts.unsafeArchive)

        // 2. Traversal ".." entry
        try runPython("""
        import io, tarfile, sys
        with tarfile.open(sys.argv[1], "w:gz") as tf:
            data = b'{"x":1}'
            ti = tarfile.TarInfo("../pwned")
            ti.size = len(data)
            tf.addfile(ti, io.BytesIO(data))
        """, args: [symTgz.path])
        let r2 = try runShell(LogicalStateScripts.restore(dir: shareDir.path, restoreBrowser: false), home: maliciousTargets)
        XCTAssertEqual(r2.code, LogicalStateScripts.unsafeArchive)

        // 3. Unauthorized path (.ssh/authorized_keys)
        try runPython("""
        import io, tarfile, sys
        with tarfile.open(sys.argv[1], "w:gz") as tf:
            data = b'placeholder'
            ti = tarfile.TarInfo(".ssh/authorized_keys")
            ti.size = len(data)
            tf.addfile(ti, io.BytesIO(data))
        """, args: [symTgz.path])
        let r3 = try runShell(LogicalStateScripts.restore(dir: shareDir.path, restoreBrowser: false), home: maliciousTargets)
        XCTAssertEqual(r3.code, LogicalStateScripts.unsafeArchive)

        // 4. Uncompressed bomb cap
        try runPython("""
        import io, tarfile, sys
        with tarfile.open(sys.argv[1], "w:gz") as tf:
            data = b'{}' + b' ' * 4096
            ti = tarfile.TarInfo(".claude.json")
            ti.size = len(data)
            tf.addfile(ti, io.BytesIO(data))
        """, args: [symTgz.path])
        let r4 = try runShell(
            LogicalStateScripts.restore(dir: shareDir.path, restoreBrowser: false, maxBytes: 1024, maxEntries: 100),
            home: maliciousTargets
        )
        XCTAssertEqual(r4.code, LogicalStateScripts.claudeTooLarge)
        XCTAssertFalse(FileManager.default.fileExists(atPath: maliciousTargets.appendingPathComponent(".claude.json").path))

        // 5. Entry count cap
        let r5 = try runShell(
            LogicalStateScripts.restore(dir: shareDir.path, restoreBrowser: false, maxBytes: 1_000_000, maxEntries: 0),
            home: maliciousTargets
        )
        XCTAssertEqual(r5.code, LogicalStateScripts.claudeTooMany)
    }

    func testExistingDestinationSymlinksAreRejectedBeforeExtractingClaudeState() throws {
        let outside = tmpRoot.appendingPathComponent("outside-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        // Valid claude-home.tgz containing .claude/settings.json
        let validTgz = shareDir.appendingPathComponent(LogicalStateScripts.claudeArchiveName)
        try runPython("""
        import io, tarfile, sys
        with tarfile.open(sys.argv[1], "w:gz") as tf:
            data = b'{"ok":true}'
            ti = tarfile.TarInfo(".claude/settings.json")
            ti.size = len(data)
            tf.addfile(ti, io.BytesIO(data))
        """, args: [validTgz.path])

        let destHome = tmpRoot.appendingPathComponent("symlinked-home", isDirectory: true)
        try FileManager.default.createDirectory(at: destHome, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: destHome.appendingPathComponent(".claude"),
            withDestinationURL: outside
        )

        let res = try runShell(LogicalStateScripts.restore(dir: shareDir.path, restoreBrowser: false), home: destHome)
        XCTAssertEqual(res.code, LogicalStateScripts.unsafeSource)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("settings.json").path))
    }

    func testInvalidBrowserArchivePreservesExistingChromiumProfile() throws {
        let existingHome = tmpRoot.appendingPathComponent("existing-browser-home", isDirectory: true)
        let existingProf = existingHome.appendingPathComponent(".config/chromium", isDirectory: true)
        try FileManager.default.createDirectory(at: existingProf, withIntermediateDirectories: true)
        let existingLocalState = Data("{\"existing\":true}".utf8)
        try existingLocalState.write(to: existingProf.appendingPathComponent("Local State"))

        // Malformed browser archive containing traversal entry "../bad"
        let badBrowserTgz = shareDir.appendingPathComponent(LogicalStateScripts.browserArchiveName)
        try runPython("""
        import io, tarfile, sys
        with tarfile.open(sys.argv[1], "w:gz") as tf:
            data = b'evil'
            ti = tarfile.TarInfo("../bad")
            ti.size = len(data)
            tf.addfile(ti, io.BytesIO(data))
        """, args: [badBrowserTgz.path])

        let res = try runShell(LogicalStateScripts.restore(dir: shareDir.path, restoreBrowser: true), home: existingHome)
        XCTAssertEqual(res.code, LogicalStateScripts.unsafeArchive)
        XCTAssertEqual(try Data(contentsOf: existingProf.appendingPathComponent("Local State")), existingLocalState)
    }

    func testStreamingEntryLimitRejectsExcessiveEntries() throws {
        let manyTgz = shareDir.appendingPathComponent(LogicalStateScripts.claudeArchiveName)
        try runPython("""
        import tarfile, sys
        with tarfile.open(sys.argv[1], "w:gz") as tf:
            for i in range(200):
                ti = tarfile.TarInfo(f".claude/dir_{i}")
                ti.type = tarfile.DIRTYPE
                tf.addfile(ti)
        """, args: [manyTgz.path])

        let destHome = tmpRoot.appendingPathComponent("streaming-cap-home", isDirectory: true)
        try FileManager.default.createDirectory(at: destHome, withIntermediateDirectories: true)
        let res = try runShell(
            LogicalStateScripts.restore(dir: shareDir.path, restoreBrowser: false, maxBytes: 1_000_000, maxEntries: 50),
            home: destHome
        )
        XCTAssertEqual(res.code, LogicalStateScripts.claudeTooMany)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destHome.appendingPathComponent(".claude").path))
    }

    func testUnreadableSourceDirectoryFailsBackupInsteadOfSilentlyOmitting() throws {
        let claudeDir = guestHome.appendingPathComponent(".claude", isDirectory: true)
        let lockedSubdir = claudeDir.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedSubdir, withIntermediateDirectories: true)
        try Data("{\"ok\":true}".utf8).write(to: guestHome.appendingPathComponent(".claude.json"))
        try Data("{\"secret\":false}".utf8).write(to: lockedSubdir.appendingPathComponent("state.json"))
        XCTAssertEqual(chmod(lockedSubdir.path, 0o000), 0)
        defer { _ = chmod(lockedSubdir.path, 0o700) }

        let res = try runShell(LogicalStateScripts.backup(dir: shareDir.path, includeBrowser: false))
        XCTAssertEqual(res.code, LogicalStateScripts.verifyFailed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: shareDir.appendingPathComponent(LogicalStateScripts.claudeArchiveName).path))
    }

    func testInvalidBrowserArchiveDoesNotPartiallyOverwriteClaudeState() throws {
        let existingHome = tmpRoot.appendingPathComponent("atomic-both-home", isDirectory: true)
        let existingProf = existingHome.appendingPathComponent(".config/chromium", isDirectory: true)
        try FileManager.default.createDirectory(at: existingProf, withIntermediateDirectories: true)
        let originalClaude = Data("{\"existing\":\"claude\"}".utf8)
        let originalLocalState = Data("{\"existing\":\"browser\"}".utf8)
        try originalClaude.write(to: existingHome.appendingPathComponent(".claude.json"))
        try originalLocalState.write(to: existingProf.appendingPathComponent("Local State"))

        // Valid claude-home.tgz + invalid chromium-profile.tgz
        let claudeTgz = shareDir.appendingPathComponent(LogicalStateScripts.claudeArchiveName)
        let browserTgz = shareDir.appendingPathComponent(LogicalStateScripts.browserArchiveName)
        try runPython("""
        import io, tarfile, sys
        with tarfile.open(sys.argv[1], "w:gz") as tf:
            data = b'{"new":"claude"}'
            ti = tarfile.TarInfo(".claude.json")
            ti.size = len(data)
            tf.addfile(ti, io.BytesIO(data))
        """, args: [claudeTgz.path])
        try runPython("""
        import io, tarfile, sys
        with tarfile.open(sys.argv[1], "w:gz") as tf:
            data = b'bad'
            ti = tarfile.TarInfo("../escape")
            ti.size = len(data)
            tf.addfile(ti, io.BytesIO(data))
        """, args: [browserTgz.path])

        let res = try runShell(LogicalStateScripts.restore(dir: shareDir.path, restoreBrowser: true), home: existingHome)
        XCTAssertEqual(res.code, LogicalStateScripts.unsafeArchive)
        XCTAssertEqual(try Data(contentsOf: existingHome.appendingPathComponent(".claude.json")), originalClaude)
        XCTAssertEqual(try Data(contentsOf: existingProf.appendingPathComponent("Local State")), originalLocalState)

        let leftoverStaging = try FileManager.default.contentsOfDirectory(atPath: existingHome.path)
            .filter { $0.hasPrefix(".cch-restore.") }
        XCTAssertEqual(leftoverStaging, [])
    }

    func testArchiveLimitsMatchBothWays() throws {
        for browser in [false, true] {
            let path = browser ? ".config/chromium/Default/IndexedDB" : ".claude"
            let folder = guestHome.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let payload = Data(repeating: 65, count: 32)
            let file = folder.appendingPathComponent("data")
            try payload.write(to: file)
            let entries = browser ? 3 : 2 // includes each directory, excludes the staging root
            let restored = tmpRoot.appendingPathComponent("restored-\(browser)")
            try FileManager.default.createDirectory(at: restored, withIntermediateDirectories: true)
            func backup(_ bytes: UInt64, _ count: Int, compressed: UInt64 = 4096) throws -> Int32 {
                try runShell(LogicalStateScripts.backup(dir: shareDir.path, maxBytes: bytes,
                                                       maxEntries: count, maxCompressedBytes: compressed)).code
            }
            func restore(_ bytes: UInt64, _ count: Int) throws -> Int32 {
                try runShell(LogicalStateScripts.restore(dir: shareDir.path, maxBytes: bytes, maxEntries: count),
                             home: restored).code
            }
            XCTAssertEqual(try backup(32, entries), 0)
            try checkManifest(claude: !browser, browser: browser)
            let byteError: Int32 = browser ? 10 : 8
            let countError: Int32 = browser ? 11 : 9
            XCTAssertEqual(try restore(31, entries), byteError)
            XCTAssertEqual(try restore(32, entries - 1), countError)
            XCTAssertEqual(try restore(32, entries), 0)
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(path + "/data")), payload)
            for url in try FileManager.default.contentsOfDirectory(at: shareDir, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: url)
            }
            XCTAssertEqual(try backup(31, entries), byteError)
            try Data().write(to: folder.appendingPathComponent("extra"))
            XCTAssertEqual(try backup(32, entries), countError)
            XCTAssertEqual(try backup(32, entries + 1, compressed: 32), browser ? 13 : 12)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shareDir.path), [])
            XCTAssertEqual(try Data(contentsOf: file), payload)
            try FileManager.default.removeItem(at: folder)
        }
    }

    func testLargeMemberWithLongNameAndDamagedGzipTrailer() throws {
        let name = ".claude/" + String(repeating: "a", count: 180)
        let file = guestHome.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(repeating: 0, count: 2 * 1024 * 1024 + 1)
        try data.write(to: file)
        XCTAssertEqual(try runShell(LogicalStateScripts.backup(dir: shareDir.path)).code, 0)
        let fresh = tmpRoot.appendingPathComponent("fresh")
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        let restore = LogicalStateScripts.restore(dir: shareDir.path)
        XCTAssertEqual(try runShell(restore, home: fresh).code, 0)
        XCTAssertEqual(try Data(contentsOf: fresh.appendingPathComponent(name)), data)
        let archive = shareDir.appendingPathComponent(LogicalStateScripts.claudeArchiveName)
        try Data(contentsOf: archive).dropLast().write(to: archive)
        try Data("original".utf8).write(to: file)
        XCTAssertEqual(try runShell(restore).code, LogicalStateScripts.unsafeArchive)
        XCTAssertEqual(try Data(contentsOf: file), Data("original".utf8))
    }

    func testTruncatedMemberBombAndEmptyFilesNeverInstall() throws {
        let archive = shareDir.appendingPathComponent(LogicalStateScripts.claudeArchiveName)
        let original = guestHome.appendingPathComponent(".claude.json")
        try Data("{}".utf8).write(to: original)
        for (kind, code) in [("short", 6), ("excess", 6), ("bomb", 8), ("empty", 9), ("device", 6)] {
            try runPython("""
            import gzip, io, sys, tarfile
            path, kind = sys.argv[1:]
            entry = tarfile.TarInfo(".claude/data")
            if kind in ("short", "excess"):
                entry.size = 16 if kind == "short" else 1
                with gzip.open(path, "wb") as f:
                    f.write(entry.tobuf() + (b"x" if kind == "short" else b"x"*1024))
            else:
                with tarfile.open(path, "w:gz") as tf:
                    if kind == "bomb":
                        entry.size = 8 * 1024 * 1024
                        tf.addfile(entry, io.BytesIO(bytes(entry.size)))
                    elif kind == "device":
                        entry.type = tarfile.CHRTYPE
                        tf.addfile(entry)
                    else:
                        for i in range(10000):
                            tf.addfile(tarfile.TarInfo(f".claude/{i}"))
            """, args: [archive.path, kind])
            let result = try runShell(LogicalStateScripts.restore(dir: shareDir.path, maxBytes: 1024, maxEntries: 20))
            XCTAssertEqual(result.code, Int32(code), kind)
            XCTAssertEqual(try Data(contentsOf: original), Data("{}".utf8))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: guestHome.path), [".claude.json"])
        }
    }

    func testParseChromiumMajor() {
        XCTAssertEqual(LogicalStateScripts.parseChromiumMajor("131.0.6778.204-1~deb13u1\n"), 131)
        XCTAssertEqual(LogicalStateScripts.parseChromiumMajor("1:135.0.7049.52-1"), 135)
        XCTAssertNil(LogicalStateScripts.parseChromiumMajor(""))
        XCTAssertNil(LogicalStateScripts.parseChromiumMajor("invalid"))
        XCTAssertNil(LogicalStateScripts.parseChromiumMajor("0.1.0"))
    }

    func testRestoreClassifiesDestinationWriteAndCloseErrors() throws {
        try runPython("""
        import io, sys, tarfile
        with tarfile.open(sys.argv[1], "w:gz") as tar:
            entry = tarfile.TarInfo(".claude/fixture")
            entry.size = 8192
            tar.addfile(entry, io.BytesIO(b"x" * entry.size))
        """, args: [shareDir.appendingPathComponent(LogicalStateScripts.claudeArchiveName).path])

        // Inject only into the install step and check the exit status of the entire restore command.
        let original = LogicalStateScripts.restore(dir: shareDir.path, restoreBrowser: false)
        let marker = "install_staged_claude() {\n  python3 -I - \"$1\" \"$2\" <<'PY'\n"
        let parts = original[2].components(separatedBy: marker)
        guard parts.count == 2 else { return XCTFail("Expected one install_staged_claude block") }
        let full = LogicalStateScripts.insufficientSpace
        let failed = LogicalStateScripts.verifyFailed
        let cases: [(String, String, Int32)] = [
            ("ENOSPC", "", full), ("EIO", "", failed), ("EDQUOT", "", failed),
            ("short-ENOSPC", "", full), ("short-EIO", "", failed),
            ("ok", "ENOSPC", full), ("ok", "EIO", failed),
            ("ENOSPC", "EIO", full), ("EIO", "ENOSPC", failed), ("zero", "ENOSPC", failed),
        ]
        for (write, close, expected) in cases {
            let dest = tmpRoot.appendingPathComponent("dest-\(write)-\(close)", isDirectory: true)
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            let hook = """
            import errno, os, sys
            real_write, real_close = os.write, os.close
            def target(fd):
                return os.path.samestat(os.fstat(fd), os.stat(os.path.join(sys.argv[2], ".claude/fixture")))
            def write(fd, data):
                assert target(fd)
                mode = "\(write)"
                if mode.startswith("short-") and os.lseek(fd, 0, os.SEEK_CUR) == 0:
                    return real_write(fd, data[:4096])
                print("write", file=sys.stderr)
                if mode == "ok":
                    return real_write(fd, data)
                if mode == "zero":
                    return 0
                raise OSError(getattr(errno, mode.split("-")[-1]), "simulated write error")
            def close(fd):
                assert target(fd)
                real_close(fd)
                print("close", file=sys.stderr)
                if "\(close)":
                    raise OSError(getattr(errno, "\(close)"), "simulated close error")
            os.write, os.close = write, close
            """
            var command = original
            command[2] = parts[0] + marker + hook + "\n" + parts[1]
            let result = try runShell(command, home: dest)
            XCTAssertEqual(result.code, expected, "\(write)/\(close): \(result.stderr)")
            XCTAssertEqual(result.stderr, "write\nclose\n", "\(write)/\(close)")
        }
    }

    func testInstallStagedClaudeHandlesShortOsWritesWithoutTruncation() throws {
        let restoreScript = LogicalStateScripts.restore(dir: shareDir.path, restoreBrowser: false)[2]
        let marker = "install_staged_claude() {\n  python3 -I - \"$1\" \"$2\" <<'PY'\n"
        guard let startRange = restoreScript.range(of: marker),
              let endRange = restoreScript.range(of: "\nPY\n}", range: startRange.upperBound..<restoreScript.endIndex) else {
            return XCTFail("Could not locate install_staged_claude Python block")
        }
        let embeddedPython = String(restoreScript[startRange.upperBound..<endRange.lowerBound])

        let staged = tmpRoot.appendingPathComponent("short-write-stage", isDirectory: true)
        let dest = tmpRoot.appendingPathComponent("short-write-dest", isDirectory: true)
        try FileManager.default.createDirectory(at: staged.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        // >128 KiB payload to cover both multi-chunk reads and short writes within each chunk.
        let largePayload = Data(repeating: 0x41, count: 140_000)
        let smallPayload = Data("{\"shortWrite\":true,\"seq\":\"0123456789abcdef\"}\n".utf8)
        try smallPayload.write(to: staged.appendingPathComponent(".claude.json"))
        try largePayload.write(to: staged.appendingPathComponent(".claude/blob.bin"))

        let scriptFile = tmpRoot.appendingPathComponent("install_staged.py")
        try embeddedPython.write(to: scriptFile, atomically: true, encoding: .utf8)

        try runPython("""
        import os, runpy, sys
        real_write = os.write
        calls = [0]
        def short_write(fd, data):
            calls[0] += 1
            chunk = memoryview(data)[:4096] if len(data) > 4096 else memoryview(data)[:7]
            return real_write(fd, chunk)
        os.write = short_write
        script, src, dst = sys.argv[1], sys.argv[2], sys.argv[3]
        sys.argv = [script, src, dst]
        runpy.run_path(script, run_name='__main__')
        assert calls[0] > 35, f'expected many short writes, got {calls[0]}'
        """, args: [scriptFile.path, staged.path, dest.path])

        XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent(".claude.json")), smallPayload)
        XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent(".claude/blob.bin")), largePayload)

        // Zero-byte os.write must fail with verifyFailed instead of looping forever.
        let zeroDest = tmpRoot.appendingPathComponent("zero-write-dest", isDirectory: true)
        try FileManager.default.createDirectory(at: zeroDest, withIntermediateDirectories: true)
        let zeroRes = try runShell(["/usr/bin/env", "python3", "-I", "-c", """
        import os, runpy, sys
        os.write = lambda fd, data: 0
        script, src, dst = sys.argv[1], sys.argv[2], sys.argv[3]
        sys.argv = [script, src, dst]
        runpy.run_path(script, run_name='__main__')
        """, scriptFile.path, staged.path, zeroDest.path])
        XCTAssertEqual(zeroRes.code, LogicalStateScripts.verifyFailed)
    }

    /// SU-5(a): `pack_claude_stage` must gracefully skip transient files unlinked mid-walk
    /// instead of crashing Python under `set -eu`.
    func testBackupPackClaudeStageSkipsVanishedTransientFile() throws {
        let script = LogicalStateScripts.backup(dir: shareDir.path)[2]
        let marker = "python3 -I - \"$HOME/.claude\" \"$CLAUDE_STAGE/.claude\" <<'PY'\n"
        guard let start = script.range(of: marker)?.upperBound,
              let end = script.range(of: "\nPY", range: start..<script.endIndex)?.lowerBound else {
            return XCTFail("pack_claude_stage embedded python not found")
        }
        let embeddedPython = String(script[start..<end])
        let scriptFile = tmpRoot.appendingPathComponent("pack_claude_stage.py")
        try embeddedPython.write(to: scriptFile, atomically: true, encoding: .utf8)

        let srcClaude = tmpRoot.appendingPathComponent("src-claude", isDirectory: true)
        let dstClaude = tmpRoot.appendingPathComponent("dst-claude", isDirectory: true)
        try FileManager.default.createDirectory(at: srcClaude.appendingPathComponent("projects"), withIntermediateDirectories: true)
        try Data(#"{"claudeAiOauth":{"accessToken":"ok"}}"#.utf8)
            .write(to: srcClaude.appendingPathComponent(".credentials.json"))
        try Data("ephemeral".utf8)
            .write(to: srcClaude.appendingPathComponent("projects/transient.tmp"))
        try Data("persisted".utf8)
            .write(to: srcClaude.appendingPathComponent("projects/keep.json"))

        // Deterministically unlink transient.tmp immediately before shutil.copy2 runs on it,
        // reproducing an active Claude Code CLI atomically renaming/unlinking a temp file mid-walk.
        let res = try runShell(["/usr/bin/env", "python3", "-I", "-c", """
        import os, runpy, shutil, sys
        real_copy2 = shutil.copy2
        unlinked = [False]
        def racing_copy2(src, dst, *args, **kwargs):
            if os.path.basename(src) == "transient.tmp" and not unlinked[0]:
                unlinked[0] = True
                os.unlink(src)
            return real_copy2(src, dst, *args, **kwargs)
        shutil.copy2 = racing_copy2
        script, src, dst = sys.argv[1], sys.argv[2], sys.argv[3]
        sys.argv = [script, src, dst]
        runpy.run_path(script, run_name='__main__')
        assert unlinked[0], "expected transient.tmp to be visited"
        """, scriptFile.path, srcClaude.path, dstClaude.path])
        XCTAssertEqual(res.code, 0, res.stderr)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dstClaude.appendingPathComponent(".credentials.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dstClaude.appendingPathComponent("projects/keep.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dstClaude.appendingPathComponent("projects/transient.tmp").path))
    }

    /// SU-5(b): `backup()` must skip `forbidden_names` inside browser `plain_dirs` so `restore()`
    /// never rejects the resulting archive with exit 6 (`unsafeArchive`).
    func testBackupSkipsForbiddenNamesInsideBrowserPlainDirsForCleanRestore() throws {
        let prof = guestHome.appendingPathComponent(".config/chromium", isDirectory: true)
        let idb = prof.appendingPathComponent("Default/IndexedDB/https_example.indexeddb.leveldb", isDirectory: true)
        let ext = prof.appendingPathComponent("Default/Extensions/abc", isDirectory: true)
        let nestedForbiddenDir = ext.appendingPathComponent("lockfile", isDirectory: true)
        try FileManager.default.createDirectory(at: idb, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedForbiddenDir, withIntermediateDirectories: true)

        try Data("ok".utf8).write(to: idb.appendingPathComponent("000001.ldb"))
        for name in ["SingletonLock", "SingletonSocket", "SingletonCookie", "RunningChromeVersion", "lockfile"] {
            try Data("forbidden".utf8).write(to: idb.appendingPathComponent(name))
        }
        try Data("nested".utf8).write(to: nestedForbiddenDir.appendingPathComponent("inside.txt"))
        try Data("{\"ok\":true}".utf8).write(to: ext.appendingPathComponent("manifest.json"))

        let bRes = try runShell(LogicalStateScripts.backup(dir: shareDir.path))
        XCTAssertEqual(bRes.code, 0, bRes.stderr)

        let browserArchive = shareDir.appendingPathComponent(LogicalStateScripts.browserArchiveName)
        let entries = try tarEntries(at: browserArchive)
        for forbidden in ["SingletonLock", "SingletonSocket", "SingletonCookie", "RunningChromeVersion", "lockfile"] {
            XCTAssertFalse(entries.contains(where: { ($0 as NSString).lastPathComponent == forbidden }),
                           "Unexpected forbidden entry \(forbidden) in \(entries)")
        }

        let restoredHome = tmpRoot.appendingPathComponent("restored-home", isDirectory: true)
        try FileManager.default.createDirectory(at: restoredHome, withIntermediateDirectories: true)
        let rRes = try runShell(LogicalStateScripts.restore(dir: shareDir.path), home: restoredHome)
        XCTAssertEqual(rRes.code, 0, "restore failed: \(rRes.stderr)")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: restoredHome.appendingPathComponent(".config/chromium/Default/IndexedDB/https_example.indexeddb.leveldb/000001.ldb").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: restoredHome.appendingPathComponent(".config/chromium/Default/Extensions/abc/manifest.json").path))
    }
}

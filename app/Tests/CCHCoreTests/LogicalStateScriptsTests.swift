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
        XCTAssertEqual(try runShell(restore).code, LogicalStateScripts.claudeDamaged)
        XCTAssertEqual(try Data(contentsOf: file), Data("original".utf8))
    }

    func testTruncatedMemberBombAndEmptyFilesNeverInstall() throws {
        let archive = shareDir.appendingPathComponent(LogicalStateScripts.claudeArchiveName)
        let original = guestHome.appendingPathComponent(".claude.json")
        try Data("{}".utf8).write(to: original)
        for (kind, code) in [("short", 23), ("excess", 23), ("bomb", 8), ("empty", 9), ("device", 6)] {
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

    // MARK: - Leftover stages, unreadable paths and destination errors

    private func makeStage(_ name: String, in home: URL, entries: [String]) throws -> URL {
        let stage = home.appendingPathComponent(name, isDirectory: true)
        for entry in entries {
            try FileManager.default.createDirectory(at: stage.appendingPathComponent(entry), withIntermediateDirectories: true)
            try Data("copy".utf8).write(to: stage.appendingPathComponent(entry + "/data"))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stage.path)
        return stage
    }

    private func stages(in home: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: home.path)
            .filter { $0.hasPrefix(".cch-backup.") || $0.hasPrefix(".cch-restore.") }.sorted()
    }

    func testLeftoverSweepOnlyRemovesOwnStages() throws {
        _ = try makeStage(".cch-backup.Ab12Cd", in: guestHome, entries: ["claude", "chromium"])
        _ = try makeStage(".cch-restore.Zz99xY", in: guestHome, entries: ["claude", "old-chromium"])
        _ = try makeStage(".cch-restore.New55n", in: guestHome, entries: ["state", "browser"])
        // An interrupted sweep: judged before, half deleted, ctimes refreshed.
        let half = try makeStage(".cch-backup.Half00", in: guestHome, entries: ["claude"])
        XCTAssertEqual(chmod(half.path, 0o1700), 0)
        try FileManager.default.createDirectory(at: guestHome.appendingPathComponent(".config/chromium"), withIntermediateDirectories: true)

        let outside = tmpRoot.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("claude"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: outside.path)
        try FileManager.default.createSymbolicLink(at: guestHome.appendingPathComponent(".cch-backup.Link00"), withDestinationURL: outside)
        // Same name and mode, but not a layout the scripts create.
        _ = try makeStage(".cch-backup.Notes1", in: guestHome, entries: ["claude", "my-notes"])
        // Restore layouts never occur below the export prefix, and the two generations never mix.
        _ = try makeStage(".cch-backup.202612", in: guestHome, entries: ["state"])
        _ = try makeStage(".cch-restore.Mixed1", in: guestHome, entries: ["claude", "browser"])
        let shared = try makeStage(".cch-backup.Open01", in: guestHome, entries: ["claude"])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shared.path)
        try Data("file".utf8).write(to: guestHome.appendingPathComponent(".cch-restore.File01"))
        for name in [".cch-restore-session", ".cch-restore-session.pending", ".cch-backup.Ab12Cd7", ".cch-backup.Ab12C", "x.cch-backup.Ab12Cd"] {
            _ = try makeStage(name, in: guestHome, entries: ["claude"])
        }
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: guestHome.path))

        XCTAssertEqual(try runShell(LogicalStateScripts.sweepLeftovers).code, 0)

        let after = Set(try FileManager.default.contentsOfDirectory(atPath: guestHome.path))
        XCTAssertEqual(before.subtracting(after), [".cch-backup.Ab12Cd", ".cch-backup.Half00", ".cch-restore.New55n", ".cch-restore.Zz99xY"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.appendingPathComponent("claude").path))
    }

    /// Files saved into an old stage long after its script ended belong to the user.
    func testLeftoverSweepKeepsStagesTouchedLater() throws {
        let deep = "claude/.claude/skills/weekly"
        var stages: [String: URL] = [:]
        for name in ["Plain1", "Added1", "Edited", "Tidied"] {
            stages[name] = try makeStage(".cch-backup." + name, in: guestHome, entries: [deep, "chromium"])
        }
        for name in ["Swaps1", "Resume", "Resum2", "Resum3"] {
            stages[name] = try makeStage(".cch-backup." + name, in: guestHome, entries: ["claude", "chromium"])
        }
        let added = stages["Added1"]!.appendingPathComponent(deep + "/draft.md")
        let edited = stages["Edited"]!.appendingPathComponent(deep + "/data")
        Thread.sleep(forTimeInterval: 3)
        try Data("new draft".utf8).write(to: added)
        let handle = try FileHandle(forWritingTo: edited)
        try handle.write(contentsOf: Data("edit".utf8))
        try handle.close()
        // Moving a top-level folder away afterwards refreshes the root's mtime. The oldest copy still limits the window.
        try Data("draft".utf8).write(to: stages["Tidied"]!.appendingPathComponent(deep + "/draft.md"))
        try FileManager.default.moveItem(at: stages["Tidied"]!.appendingPathComponent("chromium"),
                                         to: tmpRoot.appendingPathComponent("moved"))
        let sweep = LogicalStateScripts.sweepLeftovers.map { $0.replacingOccurrences(of: "root) + 900", with: "root) + 2") }
        XCTAssertNotEqual(sweep, LogicalStateScripts.sweepLeftovers)
        // Every remaining ctime is late here: the file was replaced, then its only sibling moved away.
        let replaced = stages["Swaps1"]!
        try Data("mine".utf8).write(to: replaced.appendingPathComponent("claude/data"), options: .atomic)
        try FileManager.default.moveItem(at: replaced.appendingPathComponent("chromium"), to: tmpRoot.appendingPathComponent("moved-2"))
        // Marked by an interrupted sweep. Refreshed directories are its own doing, a new file or link is not.
        for name in ["Resume", "Resum2", "Resum3"] {
            try FileManager.default.removeItem(at: stages[name]!.appendingPathComponent("claude/data"))
            XCTAssertEqual(chmod(stages[name]!.path, 0o1700), 0)
        }
        try Data("mine".utf8).write(to: stages["Resum2"]!.appendingPathComponent("claude/draft.md"))
        try FileManager.default.createSymbolicLink(at: stages["Resum3"]!.appendingPathComponent("claude/project"), withDestinationURL: tmpRoot)

        // ctime cannot be set, so judge with a two-second window instead of waiting 15 minutes.
        XCTAssertEqual(try runShell(sweep).code, LogicalStateScripts.leftoversKept)
        XCTAssertEqual(try self.stages(in: guestHome), [".cch-backup.Added1", ".cch-backup.Edited", ".cch-backup.Resum2", ".cch-backup.Resum3", ".cch-backup.Swaps1", ".cch-backup.Tidied"])
        XCTAssertEqual(try String(contentsOf: added, encoding: .utf8), "new draft")
        XCTAssertEqual(try String(contentsOf: edited, encoding: .utf8), "edit")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stages["Added1"]!.appendingPathComponent(deep + "/data").path))
    }

    /// Killed between the two renames, the stage holds the only copy of the browser profile.
    func testLeftoverSweepPutsBackDisplacedBrowserProfile() throws {
        try FileManager.default.createDirectory(at: guestHome.appendingPathComponent(".config"), withIntermediateDirectories: true)
        _ = try makeStage(".cch-restore.Aa11Bb", in: guestHome, entries: ["old-chromium", "chromium"])
        XCTAssertEqual(try runShell(LogicalStateScripts.sweepLeftovers).code, 0)
        XCTAssertEqual(try String(contentsOf: guestHome.appendingPathComponent(".config/chromium/data"), encoding: .utf8), "copy")
        XCTAssertEqual(try stages(in: guestHome), [])

        // Not installed, and something else created a profile since: neither copy may go.
        _ = try makeStage(".cch-restore.Dd33Ee", in: guestHome, entries: ["old-chromium", "browser"])
        XCTAssertEqual(try runShell(LogicalStateScripts.sweepLeftovers).code, LogicalStateScripts.leftoversKept)
        XCTAssertEqual(try stages(in: guestHome), [".cch-restore.Dd33Ee"])

        // Nowhere to put it back: keep the whole stage.
        let other = tmpRoot.appendingPathComponent("other", isDirectory: true)
        _ = try makeStage(".cch-restore.Cc22Dd", in: other, entries: ["old-chromium"])
        XCTAssertEqual(try runShell(LogicalStateScripts.sweepLeftovers, home: other).code, LogicalStateScripts.leftoversKept)
        XCTAssertEqual(try stages(in: other), [".cch-restore.Cc22Dd"])
        // Never through a link.
        let elsewhere = tmpRoot.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: other.appendingPathComponent(".config"), withDestinationURL: elsewhere)
        XCTAssertEqual(try runShell(LogicalStateScripts.sweepLeftovers, home: other).code, LogicalStateScripts.leftoversKept)
        XCTAssertEqual(try stages(in: other), [".cch-restore.Cc22Dd"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), [])
    }

    /// One archive out of reach must not turn into a "successful" restore of the other.
    func testRestoreFailsWhenARequiredArchiveIsMissing() throws {
        try Data("{}".utf8).write(to: guestHome.appendingPathComponent(".claude.json"))
        let source = guestHome.appendingPathComponent(".config/chromium", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: source.appendingPathComponent("Local State"))
        XCTAssertEqual(try runShell(LogicalStateScripts.backup(dir: shareDir.path)).code, 0)

        var index = 0
        func attempt(hiding hidden: String?, browser: Bool = true, needClaude: Bool, needBrowser: Bool) throws -> (Int32, [String]) {
            index += 1
            let home = tmpRoot.appendingPathComponent("home-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try Data("untouched".utf8).write(to: home.appendingPathComponent("marker"))
            let aside = tmpRoot.appendingPathComponent("aside")
            if let hidden { try FileManager.default.moveItem(at: shareDir.appendingPathComponent(hidden), to: aside) }
            defer { if let hidden { try? FileManager.default.moveItem(at: aside, to: shareDir.appendingPathComponent(hidden)) } }
            let code = try runShell(LogicalStateScripts.restore(dir: shareDir.path, restoreBrowser: browser,
                                                               requireClaude: needClaude, requireBrowser: needBrowser), home: home).code
            return (code, try FileManager.default.contentsOfDirectory(atPath: home.path).sorted())
        }
        let claude = LogicalStateScripts.claudeArchiveName, browser = LogicalStateScripts.browserArchiveName
        for (hidden, expected) in [(claude, LogicalStateScripts.claudeUnreadable), (browser, LogicalStateScripts.browserUnreadable)] {
            let (code, entries) = try attempt(hiding: hidden, needClaude: true, needBrowser: true)
            XCTAssertEqual(code, expected, hidden)
            XCTAssertEqual(entries, ["marker"], hidden)
        }
        var result = try attempt(hiding: nil, needClaude: true, needBrowser: true)
        XCTAssertEqual(result.0, 0)
        XCTAssertEqual(result.1, [".claude.json", ".config", "marker"])
        // Backups with a single category, and a browser archive the user chose to skip.
        result = try attempt(hiding: browser, needClaude: true, needBrowser: false)
        XCTAssertEqual(result.0, 0)
        XCTAssertEqual(result.1, [".claude.json", "marker"])
        result = try attempt(hiding: claude, needClaude: false, needBrowser: true)
        XCTAssertEqual(result.0, 0)
        XCTAssertEqual(result.1, [".config", "marker"])
        result = try attempt(hiding: nil, browser: false, needClaude: true, needBrowser: false)
        XCTAssertEqual(result.0, 0)
        XCTAssertEqual(result.1, [".claude.json", "marker"])
        result = try attempt(hiding: browser, browser: false, needClaude: true, needBrowser: false)
        XCTAssertEqual(result.0, 0)
    }

    func testFailedBrowserRollbackKeepsThePreviousProfile() throws {
        try runPython("""
        import io, sys, tarfile
        with tarfile.open(sys.argv[1], "w:gz") as tar:
            entry = tarfile.TarInfo("Local State")
            entry.size = 2
            tar.addfile(entry, io.BytesIO(b"{}"))
        """, args: [shareDir.appendingPathComponent(LogicalStateScripts.browserArchiveName).path])
        let profile = guestHome.appendingPathComponent(".config/chromium", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data("previous".utf8).write(to: profile.appendingPathComponent("Local State"))
        var command = LogicalStateScripts.restore(dir: shareDir.path)
        // Moving the old profile out works. Installing the new one and putting the old one back do not.
        command[2] = """
        mv() { case "$2" in */.config/chromium) echo "mv: No space left on device" >&2; return 1;; esac; command mv "$@"; }

        """ + command[2]
        XCTAssertEqual(try runShell(command).code, LogicalStateScripts.insufficientSpace)
        XCTAssertEqual(try stages(in: guestHome).count, 1)
        XCTAssertEqual(try runShell(LogicalStateScripts.sweepLeftovers).code, 0)
        XCTAssertEqual(try stages(in: guestHome), [])
        XCTAssertEqual(try String(contentsOf: profile.appendingPathComponent("Local State"), encoding: .utf8), "previous")

        // Something else took the place meanwhile, so putting it back is not even tried.
        command[2] = command[2].replacingOccurrences(of: "echo \"mv: No space", with: "mkdir -p \"$2\"; echo \"mv: No space")
        XCTAssertEqual(try runShell(command).code, LogicalStateScripts.insufficientSpace)
        let stage = try XCTUnwrap(stages(in: guestHome).first)
        XCTAssertEqual(try String(contentsOf: guestHome.appendingPathComponent(stage + "/old-chromium/Local State"), encoding: .utf8), "previous")
        XCTAssertEqual(try runShell(LogicalStateScripts.sweepLeftovers).code, LogicalStateScripts.leftoversKept)
        XCTAssertEqual(try stages(in: guestHome), [stage])
    }

    /// Access lost while the Claude archive is being packed must not leave browser data out.
    func testBackupFailsWhenBrowserDataBecomesUnreadableMidway() throws {
        try Data("{}".utf8).write(to: guestHome.appendingPathComponent(".claude.json"))
        let profile = guestHome.appendingPathComponent(".config/chromium", isDirectory: true)
        let network = profile.appendingPathComponent("Default/Network", isDirectory: true)
        try FileManager.default.createDirectory(at: network, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: profile.appendingPathComponent("Local State"))
        try runPython("import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute('CREATE TABLE cookies (encrypted_value BLOB)'); c.commit()",
                      args: [network.appendingPathComponent("Cookies").path])
        XCTAssertEqual(try runShell(LogicalStateScripts.backup(dir: shareDir.path)).code, 0)
        for locked in [network, guestHome.appendingPathComponent(".config")] {
            for url in try FileManager.default.contentsOfDirectory(at: shareDir, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: url)
            }
            var command = LogicalStateScripts.backup(dir: shareDir.path)
            command[2] = """
            python3() { case "$*" in *claude-home.tgz.part*) chmod 0600 '\(locked.path)';; esac; command python3 "$@"; }

            """ + command[2]
            let code = try runShell(command).code
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            XCTAssertEqual(code, LogicalStateScripts.verifyFailed, locked.lastPathComponent)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shareDir.path), [])
        }
    }

    /// The shell's `-e` reads EACCES as "absent", which used to drop a whole category.
    func testBackupFailsWhenACategoryRootCannotBeExamined() throws {
        try Data("{}".utf8).write(to: guestHome.appendingPathComponent(".claude.json"))
        let config = guestHome.appendingPathComponent(".config", isDirectory: true)
        try FileManager.default.createDirectory(at: config.appendingPathComponent("chromium/Default"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: config.appendingPathComponent("chromium/Local State"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        let denied = try runShell(LogicalStateScripts.backup(dir: shareDir.path)).code
        let claudeOnly = try runShell(LogicalStateScripts.backup(dir: shareDir.path, includeBrowser: false)).code
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: config.path)
        XCTAssertEqual(denied, LogicalStateScripts.verifyFailed)
        XCTAssertEqual(claudeOnly, 0)
        XCTAssertEqual(try runShell(LogicalStateScripts.backup(dir: shareDir.path)).code, 0)
    }

    /// Runs `cmd` in its own process group with a `python3` that stalls in the given step, and SIGKILLs the
    /// group the way guestd does on disconnect. `during` runs while the script is still alive.
    private func killMidway(_ cmd: [String], home: URL, stallOn: String, during: () throws -> Void) throws {
        let bin = tmpRoot.appendingPathComponent("bin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let ready = bin.appendingPathComponent("ready")
        let wrapper = bin.appendingPathComponent("python3")
        try Data("""
        #!/bin/sh
        case "$*" in *\(stallOn)*) : > '\(ready.path)'; exec sleep 60;; esac
        exec /usr/bin/python3 "$@"
        """.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", "-c", "import os, sys; os.getpgrp() == os.getpid() or os.setsid(); os.execv(sys.argv[1], sys.argv[1:])"] + cmd
        p.environment = ProcessInfo.processInfo.environment.merging(
            ["HOME": home.path, "PATH": bin.path + ":/usr/bin:/bin"]) { _, new in new }
        try p.run()
        let deadline = Date().addingTimeInterval(20)
        while !FileManager.default.fileExists(atPath: ready.path), p.isRunning, Date() < deadline { usleep(20_000) }
        defer { kill(-p.processIdentifier, SIGKILL); p.waitUntilExit() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "script never reached \(stallOn)")
        try during()
    }

    func testKilledBackupAndRestoreAreSweptButRunningOnesAreNot() throws {
        let claude = guestHome.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: claude.appendingPathComponent("data"))
        let restored = tmpRoot.appendingPathComponent("restored", isDirectory: true)
        try FileManager.default.createDirectory(at: restored, withIntermediateDirectories: true)

        let backup = LogicalStateScripts.backup(dir: shareDir.path)
        try killMidway(backup, home: guestHome, stallOn: "claude-home.tgz.part") {
            XCTAssertEqual(try stages(in: guestHome).count, 1)
            XCTAssertEqual(try runShell(LogicalStateScripts.sweepLeftovers).code, 0)
            XCTAssertEqual(try stages(in: guestHome).count, 1, "a running backup must keep its stage")
        }
        XCTAssertEqual(try stages(in: guestHome).count, 1, "SIGKILL skips the EXIT trap")
        XCTAssertEqual(try runShell(LogicalStateScripts.sweepLeftovers).code, 0)
        XCTAssertEqual(try stages(in: guestHome), [])

        // Without the follow-up sweep, the next run clears what an earlier one left.
        try killMidway(backup, home: guestHome, stallOn: "claude-home.tgz.part") {}
        XCTAssertEqual(try stages(in: guestHome).count, 1)
        XCTAssertEqual(try runShell(backup).code, 0)
        XCTAssertEqual(try stages(in: guestHome), [])

        let restore = LogicalStateScripts.restore(dir: shareDir.path)
        try killMidway(restore, home: restored, stallOn: "claude-home.tgz") {}
        XCTAssertEqual(try stages(in: restored).count, 1)
        XCTAssertEqual(try runShell(restore, home: restored).code, 0)
        XCTAssertEqual(try stages(in: restored), [])
        XCTAssertEqual(try String(contentsOf: restored.appendingPathComponent(".claude/data"), encoding: .utf8), "payload")
    }

    /// Everything a successful export contains must fit the restore stage of this version and of 0.1.54.
    func testBackupRejectsPathsThatCannotBeRestored() throws {
        for browser in [false, true] {
            let folder = guestHome.appendingPathComponent(browser ? ".config/chromium/Default/IndexedDB" : ".claude")
            for directory in [false, true] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("x".utf8).write(to: folder.appendingPathComponent("k"))
                let item = folder.appendingPathComponent("资料-long")
                if directory { try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false) }
                else { try Data("x".utf8).write(to: item) }
                let inside = browser ? "chromium/Default/IndexedDB/资料-long" : "claude/.claude/资料-long"
                let limit = (guestHome.path + "/.cch-restore.XXXXXX/" + inside).utf8.count
                XCTAssertEqual(try runShell(LogicalStateScripts.backup(dir: shareDir.path, maxPathBytes: limit)).code, 0)
                for url in try FileManager.default.contentsOfDirectory(at: shareDir, includingPropertiesForKeys: nil) {
                    try FileManager.default.removeItem(at: url)
                }
                XCTAssertEqual(try runShell(LogicalStateScripts.backup(dir: shareDir.path, maxPathBytes: limit - 1)).code,
                               browser ? LogicalStateScripts.browserPathTooLong : LogicalStateScripts.claudePathTooLong)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shareDir.path), [])
                try FileManager.default.removeItem(at: folder)
            }
        }
    }

    /// `isfile` hides every lstat error, so an unreadable name used to vanish from a "successful" export.
    func testBackupFailsInsteadOfDroppingFilesItCannotExamine() throws {
        for browser in [false, true] {
            let folder = guestHome.appendingPathComponent(browser ? ".config/chromium/Default/IndexedDB" : ".claude")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("kept".utf8).write(to: folder.appendingPathComponent("kept"))
            // A name whose absolute path exceeds PATH_MAX, created relative to its parent.
            try runPython("""
            import os, sys
            limit = os.pathconf("/", "PC_PATH_MAX")
            os.chdir(sys.argv[1])
            path = os.getcwd()
            while limit - len(os.fsencode(path)) > 260:
                os.mkdir("d" * 200); os.chdir("d" * 200); path += "/" + "d" * 200
            room = limit - len(os.fsencode(path))
            open("f" * min(255, room + 5), "w").close()
            """, args: [folder.path])
            let result = try runShell(LogicalStateScripts.backup(dir: shareDir.path))
            XCTAssertEqual(result.code, browser ? LogicalStateScripts.browserPathTooLong : LogicalStateScripts.claudePathTooLong, result.stderr)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shareDir.path), [])
            XCTAssertEqual(try runShell(["/bin/rm", "-rf", folder.path]).code, 0)

            // Listable but not searchable: names are visible, lstat fails with EACCES.
            let locked = folder.appendingPathComponent("locked")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            try Data("lost".utf8).write(to: locked.appendingPathComponent("lost"))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path)
            let denied = try runShell(LogicalStateScripts.backup(dir: shareDir.path)).code
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            XCTAssertEqual(denied, LogicalStateScripts.verifyFailed)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shareDir.path), [])
            try FileManager.default.removeItem(at: folder)
        }
    }

    func testRestoreClassifiesErrorsOutsideTheWriteLoop() throws {
        try runPython("""
        import io, sys, tarfile
        with tarfile.open(sys.argv[1], "w:gz") as tar:
            entry = tarfile.TarInfo(".claude/sub/fixture")
            entry.size = 8192
            tar.addfile(entry, io.BytesIO(b"x" * entry.size))
        with tarfile.open(sys.argv[2], "w:gz") as tar:
            entry = tarfile.TarInfo("Local State")
            entry.size = 2
            tar.addfile(entry, io.BytesIO(b"{}"))
        """, args: [LogicalStateScripts.claudeArchiveName, LogicalStateScripts.browserArchiveName]
            .map { shareDir.appendingPathComponent($0).path })
        let original = LogicalStateScripts.restore(dir: shareDir.path)
        let install = "install_staged_claude() {\n  python3 -I - \"$1\" \"$2\" <<'PY'\n"
        let extract = "inspect_and_extract() {\n  python3 -I - \"$1\" \"$2\" \"$3\" <<'PY'\n"
        // The hook raises `code` when `target` is called on a path or descriptor matching the step.
        func hook(_ target: String, _ code: String) -> String {
            """
            import builtins, errno, gzip, os, sys
            def boom(*a, **k):
                raise OSError(errno.\(code), "simulated")
            real_mkdir, real_open, real_bopen = os.mkdir, os.open, builtins.open
            if "\(target)" == "mkdir":
                os.mkdir = boom
            elif "\(target)" == "open":
                os.open = lambda p, flags, *a, **k: boom() if flags & os.O_CREAT else real_open(p, flags, *a, **k)
            elif "\(target)" == "fchmod":
                os.fchmod = boom
            elif "\(target)" == "create":
                builtins.open = lambda p, mode="r", *a, **k: boom() if "w" in mode else real_bopen(p, mode, *a, **k)
            elif "\(target)" == "source":
                builtins.open = lambda p, mode="r", *a, **k: boom() if mode == "rb" else real_bopen(p, mode, *a, **k)
            elif "\(target)" == "stat":
                real_stat = os.stat
                os.stat = lambda p, *a, **k: boom() if str(p).endswith("fixture") else real_stat(p, *a, **k)
            elif "\(target)" == "archive":
                gzip.GzipFile.read = boom

            """
        }
        let full = LogicalStateScripts.insufficientSpace, failed = LogicalStateScripts.verifyFailed
        let unreadable = LogicalStateScripts.claudeUnreadable
        let cases: [(String, String, String, Int32)] = [
            (install, "mkdir", "ENOSPC", full), (install, "mkdir", "EIO", failed),
            (install, "open", "ENOSPC", full), (install, "open", "EIO", failed),
            (install, "fchmod", "ENOSPC", full), (install, "fchmod", "EIO", failed),
            (install, "source", "ENOSPC", failed), (install, "source", "EIO", failed),
            (extract, "mkdir", "ENOSPC", full), (extract, "create", "ENOSPC", full),
            (extract, "create", "EIO", failed),
            (extract, "source", "ENOSPC", unreadable), (install, "stat", "ENOSPC", failed),
            (extract, "archive", "ENOSPC", unreadable), (extract, "archive", "EIO", unreadable),
        ]
        for (index, (marker, target, code, expected)) in cases.enumerated() {
            let parts = original[2].components(separatedBy: marker)
            guard parts.count == 2 else { return XCTFail("Expected one block for \(marker)") }
            let dest = tmpRoot.appendingPathComponent("dest-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            var command = original
            command[2] = parts[0] + marker + hook(target, code) + parts[1]
            let result = try runShell(command, home: dest)
            XCTAssertEqual(result.code, expected, "\(target)/\(code): \(result.stderr)")
            XCTAssertEqual(try stages(in: dest), [])
        }
        // Shell steps that touch the destination.
        for (tool, match) in [("mktemp", "*"), ("mkdir", "*/.config"), ("mv", "*/.config/chromium"), ("chmod", "*/.cch-restore.*")] {
            for (message, expected) in [("No space left on device", full), ("Input/output error", failed)] {
                let bin = tmpRoot.appendingPathComponent("bin-\(tool)-\(expected)", isDirectory: true)
                let dest = tmpRoot.appendingPathComponent("dest-\(tool)-\(expected)", isDirectory: true)
                for url in [bin, dest] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
                let stub = bin.appendingPathComponent(tool)
                try Data("""
                #!/bin/sh
                for last; do :; done
                case "$last" in \(match)) echo "\(tool): $last: \(message)" >&2; exit 1;; esac
                PATH=/usr/bin:/bin; exec \(tool) "$@"
                """.utf8).write(to: stub)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
                var command = original
                command[2] = "PATH='\(bin.path)':$PATH\n" + command[2]
                XCTAssertEqual(try runShell(command, home: dest).code, expected, "\(tool): \(message)")
                XCTAssertEqual(try stages(in: dest), [])
            }
        }
    }

    /// Puts Python in front of one embedded block of a script.
    private func inject(_ hook: String, after marker: String, in command: [String]) throws -> [String] {
        let parts = command[2].components(separatedBy: marker)
        guard parts.count == 2 else { throw POSIXError(.EINVAL) }
        var command = command
        command[2] = parts[0] + marker + hook + "\n" + parts[1]
        return command
    }

    private let stageMarker = "python3 -I - \"$HOME/.claude\" \"$CLAUDE_STAGE/.claude\" <<'PY' || STATUS=$?\n"

    /// A file moved from a folder not listed yet into one already listed is seen under neither name.
    func testBackupCopiesAgainWhenFilesMoveDuringTheCopy() throws {
        let projects = guestHome.appendingPathComponent(".claude/projects")
        let log = tmpRoot.appendingPathComponent("attempts")
        for (mode, code, attempts) in [("once", 0, 2), ("always", LogicalStateScripts.claudeKeepsChanging, 3), ("fresh", 0, 1)] {
            for (folder, file) in [("one", "a.json"), ("two", "b.json")] {
                let url = projects.appendingPathComponent(folder)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: url.appendingPathComponent(file))
            }
            try Data().write(to: log)
            Thread.sleep(forTimeInterval: 0.05)
            let command = try inject("""
            import os, shutil, sys
            projects, log, moves = sys.argv[1] + "/projects/", "\(log.path)", "\(mode)"
            homes = {"one": "a.json", "two": "b.json"}
            first = os.path.getsize(log) == 0
            with open(log, "a") as f:
                f.write("x")
            if moves == "always":
                for home, name in homes.items():
                    for place in homes:
                        if place != home and os.path.exists(projects + place + "/" + name):
                            os.rename(projects + place + "/" + name, projects + home + "/" + name)
            real_copy2, done = shutil.copy2, []
            def copy2(source, target, *args, **kwargs):
                here = os.path.basename(os.path.dirname(source))
                if here in homes and not done and (first or moves == "always"):
                    done.append(here)
                    there = "two" if here == "one" else "one"
                    if moves == "fresh":
                        # Ordinary temporary files coming and going lose nothing.
                        os.unlink(projects + there + "/" + homes[there])
                        open(projects + here + "/new.json", "w").close()
                    else:
                        os.rename(projects + there + "/" + homes[there], projects + here + "/" + homes[there])
                return real_copy2(source, target, *args, **kwargs)
            shutil.copy2 = copy2
            """, after: stageMarker, in: LogicalStateScripts.backup(dir: shareDir.path))
            let result = try runShell(command)
            XCTAssertEqual(result.code, code, "\(mode): \(result.stderr)")
            XCTAssertEqual(try Data(contentsOf: log).count, attempts, mode)
            XCTAssertEqual(try stages(in: guestHome), [])
            if code == 0 {
                let names = Set(try tarEntries(at: shareDir.appendingPathComponent(LogicalStateScripts.claudeArchiveName))
                    .map { ($0 as NSString).lastPathComponent }.filter { $0.hasSuffix(".json") })
                if mode == "once" { XCTAssertEqual(names, ["a.json", "b.json"]) } else { XCTAssertEqual(names.count, 1) }
            } else {
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shareDir.path), [])
            }
            for url in try FileManager.default.contentsOfDirectory(at: shareDir, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: url)
            }
            try FileManager.default.removeItem(at: projects)
        }
    }

    /// The same, onto the name of a file already copied: only the older content would be in the backup.
    func testBackupCopiesAgainWhenAFileMovesOntoACopiedOne() throws {
        let projects = guestHome.appendingPathComponent(".claude/projects")
        for folder in ["one", "two"] {
            let url = projects.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(folder.utf8).write(to: url.appendingPathComponent("session.jsonl"))
        }
        let log = tmpRoot.appendingPathComponent("attempts")
        try Data().write(to: log)
        Thread.sleep(forTimeInterval: 0.05)
        let command = try inject("""
        import os, shutil, sys
        projects, log = sys.argv[1] + "/projects/", "\(log.path)"
        moves = [] if os.path.getsize(log) else ["pending"]
        with open(log, "a") as f:
            f.write("x")
        real_copy2 = shutil.copy2
        def copy2(source, target, *args, **kwargs):
            result = real_copy2(source, target, *args, **kwargs)
            if moves:
                moves.clear()
                there = "two" if source.endswith("one/session.jsonl") else "one"
                os.rename(projects + there + "/session.jsonl", source)
            return result
        shutil.copy2 = copy2
        """, after: stageMarker, in: LogicalStateScripts.backup(dir: shareDir.path))
        XCTAssertEqual(try runShell(command).code, 0)
        XCTAssertEqual(try Data(contentsOf: log).count, 2)
        let restored = tmpRoot.appendingPathComponent("restored", isDirectory: true)
        try FileManager.default.createDirectory(at: restored, withIntermediateDirectories: true)
        XCTAssertEqual(try runShell(LogicalStateScripts.restore(dir: shareDir.path), home: restored).code, 0)
        var found = 0
        for folder in ["one", "two"] {
            let path = ".claude/projects/\(folder)/session.jsonl"
            guard let kept = try? Data(contentsOf: guestHome.appendingPathComponent(path)) else { continue }
            found += 1
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(path)), kept)
        }
        XCTAssertEqual(found, 1)
    }

    /// Runs one export while `events` changes the source, with folders and files visited in name order.
    /// An event is named after the file just copied ("copied one/a"), the folder whose names were just read
    /// ("listed one") or are about to be read again by the second pass ("check one"), or "start" and
    /// "checked", before the first pass and after the second.
    private func exportWhileMoving(_ files: [String], _ events: String) throws -> (attempts: Int, backup: [String: String], source: [String: String]) {
        let projects = guestHome.appendingPathComponent(".claude/projects")
        let log = tmpRoot.appendingPathComponent("attempts")
        let unpacked = tmpRoot.appendingPathComponent("unpacked")
        for url in [projects, log, unpacked, shareDir!] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        for file in files {
            let url = projects.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(file.utf8).write(to: url)
        }
        try Data().write(to: log)
        Thread.sleep(forTimeInterval: 0.05)
        let command = try inject("""
        import os, shutil, sys, time
        projects = sys.argv[1] + "/projects"
        os.chdir(projects)
        def write(path, text):
            with open(path, "w") as f:
                f.write(text)
        events = {}
        \(events)
        if os.path.getsize("\(log.path)"):
            events = {}
        with open("\(log.path)", "a") as f:
            f.write("x")
        def fire(event):
            events.pop(event, lambda: None)()
        def short(path):
            return os.path.relpath(path, projects)
        real_copy2, real_walk, passes = shutil.copy2, os.walk, []
        def copy2(source, target, *args, **kwargs):
            result = real_copy2(source, target, *args, **kwargs)
            fire("copied " + short(source))
            return result
        def walk(top, **kwargs):
            passes.append(top)
            if len(passes) == 1:
                time.sleep(0.02)
                fire("start")
            for root, dirs, files in real_walk(top, **kwargs):
                dirs.sort()
                files.sort()
                if len(passes) == 1:
                    fire("listed " + short(root))
                yield root, dirs, files
            if len(passes) == 2:
                fire("checked")
        real_scandir = os.scandir
        def scandir(path):
            if len(passes) == 2:
                fire("check " + short(path))
            return real_scandir(path)
        shutil.copy2, os.walk, os.scandir = copy2, walk, scandir
        """, after: stageMarker, in: LogicalStateScripts.backup(dir: shareDir.path))
        let result = try runShell(command)
        XCTAssertEqual(result.code, 0, result.stderr)
        XCTAssertEqual(try stages(in: guestHome), [])
        try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: true)
        let archive = shareDir.appendingPathComponent(LogicalStateScripts.claudeArchiveName).path
        XCTAssertEqual(try runShell(["/usr/bin/tar", "-xzf", archive, "-C", unpacked.path]).code, 0)
        /// Links are not exported, so they are left out here too.
        func tree(_ root: URL) throws -> [String: String] {
            var found: [String: String] = [:]
            for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
                let url = root.appendingPathComponent(path)
                switch try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType {
                case .typeDirectory?: found[path] = "folder"
                case .typeRegular?: found[path] = try String(contentsOf: url, encoding: .utf8)
                default: break
                }
            }
            return found
        }
        return (try Data(contentsOf: log).count, try tree(unpacked.appendingPathComponent(".claude/projects")), try tree(projects))
    }

    /// Something moved after it was copied, to a place copied later, used to be in the backup under both names.
    func testBackupKeepsOnlyTheCurrentNameOfWhatMoved() throws {
        let files = ["one/a", "one/d/child", "one/d/sub/child", "one/stay", "two/m", "three/z"]
        for (label, attempts, events) in [
            ("to a folder copied later", 1, """
            def move():
                os.rename("one/a", "two/a")
                os.rename("one/d", "two/d")
            events["copied three/z"] = move
            """),
            ("to a folder copied already", 2, """
            def move():
                os.rename("two/m", "one/m")
            events["copied three/z"] = move
            """),
            ("one by one, then the empty folder is removed", 1, """
            def move():
                os.mkdir("two/d")
                os.rename("one/d/child", "two/d/child")
                os.rename("one/d/sub/child", "two/d/child2")
                os.rmdir("one/d/sub")
                os.rmdir("one/d")
            events["copied three/z"] = move
            """),
            ("some files stay in the old folder", 1, """
            events["copied three/z"] = lambda: os.rename("one/d/sub/child", "two/child")
            """),
            ("a link is left at the old place", 1, """
            def move():
                os.rename("one/d", "two/d")
                os.symlink("../two/d", "one/d")
            events["copied three/z"] = move
            """),
            ("onto an empty folder already listed", 2, """
            events["start"] = lambda: os.mkdir("two/d")
            def replace():
                os.rmdir("two/d")
                os.rename("one/a", "two/d")
            events["listed two/d"] = replace
            """),
            ("again, while the second pass runs", 1, """
            events["copied three/z"] = lambda: os.rename("one/a", "two/a")
            events["copied two/a"] = lambda: os.rename("two/a", "one/a")
            events["check two"] = lambda: os.rename("one/a", "two/a")
            """),
        ] {
            let result = try exportWhileMoving(files, events)
            XCTAssertEqual(result.attempts, attempts, label)
            XCTAssertEqual(result.backup, result.source, label)
        }
    }

    /// Whatever happens after the names were looked up, one copy of everything stays.
    func testBackupNeverDropsBothNames() throws {
        let files = ["one/a", "two/m", "three/z"]
        for (label, events) in [
            ("moved back after the check", """
            events["copied three/z"] = lambda: os.rename("one/a", "two/a")
            events["checked"] = lambda: os.rename("two/a", "one/a")
            """),
            ("moved on after the check", """
            events["copied three/z"] = lambda: os.rename("one/a", "two/a")
            events["checked"] = lambda: os.rename("two/a", "three/a")
            """),
            ("moved past the check", """
            events["copied three/z"] = lambda: os.rename("one/a", "two/a")
            events["check two"] = lambda: os.rename("two/a", "one/a")
            """),
        ] {
            let result = try exportWhileMoving(files, events)
            XCTAssertEqual(result.attempts, 1, label)
            XCTAssertTrue(result.backup.values.contains("one/a"), label)
        }
    }

    /// The copy under the current name can be cut short, or not be a copy of that file at all.
    func testBackupDropsAnOldNameOnlyIfTheOtherCopyHasItsContent() throws {
        for (label, content, events) in [
            ("rewritten in place while it was copied again", "one/a", """
            def move():
                os.rename("one/a", "two/a")
                write("two/a", "")
            events["copied one/a"] = move
            events["copied two/a"] = lambda: write("two/a", "one/a")
            """),
            ("swapped for another file while it was copied again", "one/a", """
            def move():
                os.rename("one/a", "two/a")
            def swap(source):
                if source.endswith("/two/a"):
                    os.rename("two/a", "aside")
                    write("two/a", "other")
            def back():
                os.rename("aside", "two/a")
            opened, inner = [], shutil.copy2
            def copy(source, target, **kwargs):
                swap(source)
                return inner(source, target, **kwargs)
            shutil.copy2 = copy
            events["copied one/a"] = move
            events["copied two/a"] = back
            """),
            ("a new file takes the name of a copied folder", "new", """
            events["start"] = lambda: (os.mkdir("one/b"), write("three/new", "new"))
            def move():
                os.rmdir("one/b")
                os.rename("three/new", "one/b")
            events["copied three/new"] = move
            """),
        ] {
            let result = try exportWhileMoving(["one/a", "three/z", "two/m"], events)
            XCTAssertEqual(result.attempts, 1, label)
            XCTAssertTrue(result.source.values.contains(content), label)
            XCTAssertTrue(result.backup.values.contains(content), label)
        }
    }

    /// Claude Code writes a temporary file and renames it over the real one.
    func testBackupLeavesOutTheTemporaryNameOfASavedFile() throws {
        for (label, temporary, moment) in [
            ("renamed before the real one is copied", "one/.s.tmp", "copied one/.s.tmp"),
            ("renamed after the real one was copied", "one/s.tmp", "copied one/s.tmp"),
        ] {
            for whole in [true, false] {
                let result = try exportWhileMoving(["one/s", "two/m"], """
                def save():
                    if not \(whole ? "True" : "False"):
                        with open("\(temporary)", "a") as f:
                            f.write("w")
                    os.rename("\(temporary)", "one/s")
                events["start"] = lambda: write("\(temporary)", "\(whole ? "new" : "ne")")
                events["\(moment)"] = save
                """)
                XCTAssertEqual(result.attempts, 1, label)
                XCTAssertEqual(result.backup, result.source, label)
                XCTAssertEqual(result.backup["one/s"], "new", label)
            }
        }
        // The previous version is kept under another name, and the name itself is taken by a new file.
        let result = try exportWhileMoving(["one/s", "two/m"], """
        def save():
            os.rename("one/s", "two/s.old")
            write("one/s", "new")
        events["copied one/s"] = save
        """)
        XCTAssertEqual(result.attempts, 1)
        XCTAssertEqual(Set(result.backup.keys), Set(result.source.keys))
        XCTAssertEqual(result.backup["two/s.old"], "one/s")
    }

    /// Several names of one file are all real, until one is removed or renamed.
    func testBackupKeepsEveryHardLinkThatIsStillThere() throws {
        for (label, change) in [
            ("both stay", "None"),
            ("one is removed", "os.unlink('one/a')"),
            ("one is renamed", "os.rename('one/a', 'two/b')"),
        ] {
            let result = try exportWhileMoving(["one/a", "one/z", "three/z"], """
            events["start"] = lambda: (os.mkdir("two"), os.link("one/a", "two/a"))
            events["copied one/z"] = lambda: \(change)
            """)
            XCTAssertEqual(result.attempts, 1, label)
            XCTAssertEqual(result.backup, result.source, label)
        }
    }

    /// A number freed by deleting a file goes to the next new one, which does not make them the same file.
    func testBackupDoesNotMistakeAReusedInodeForAMove() throws {
        for content in ["unrelated", "two/b"] {
            let result = try exportWhileMoving(["one/a", "two/m"], """
            old = os.lstat("one/a")
            class Reused:
                def __init__(self, info):
                    self.info = info
                def __getattr__(self, name):
                    return old.st_ino if name == "st_ino" else getattr(self.info, name)
            real_lstat = os.lstat
            def lstat(path, **kwargs):
                info = real_lstat(path, **kwargs)
                return Reused(info) if str(path).endswith("/two/b") else info
            os.lstat = lstat
            def replace():
                os.unlink("one/a")
                write("two/b", "\(content)")
                os.utime("two/b", ns=(old.st_atime_ns, old.st_mtime_ns))
            events["copied one/a"] = replace
            """)
            XCTAssertEqual(result.attempts, 1)
            XCTAssertEqual(result.backup["one/a"], "one/a")
            XCTAssertEqual(result.backup["two/b"], content)
        }
    }

    /// An error while looking at a login database used to read as "empty", leaving only the bookmarks.
    func testBackupFailsWhenADatabaseCannotBeExamined() throws {
        let profile = guestHome.appendingPathComponent(".config/chromium/Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: profile.appendingPathComponent("Bookmarks"))
        try Data().write(to: profile.appendingPathComponent("Cookies"))
        let original = LogicalStateScripts.backup(dir: shareDir.path)
        let failing = try inject("""
        import errno, os
        real_lstat = os.lstat
        def lstat(path):
            if path.endswith("Default/Cookies"):
                raise OSError(errno.EIO, "simulated")
            return real_lstat(path)
        os.lstat = lstat
        """, after: "has_data() {\n  RC=0\n  python3 -I - \"$1\" <<'PY' || RC=$?\n", in: original)
        XCTAssertEqual(try runShell(failing).code, LogicalStateScripts.verifyFailed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shareDir.path), [])
        // A database that really is empty holds nothing to lose.
        XCTAssertEqual(try runShell(original).code, 0)
        try checkManifest(claude: false, browser: true)
    }

    func testBackupTellsTheTwoFullDisksApart() throws {
        let claude = guestHome.appendingPathComponent(".claude")
        let profile = guestHome.appendingPathComponent(".config/chromium/Default")
        for url in [claude, profile] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try Data("{}".utf8).write(to: guestHome.appendingPathComponent(".claude.json"))
        try Data("{}".utf8).write(to: claude.appendingPathComponent("data"))
        try runPython("import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute('CREATE TABLE cookies (encrypted_value BLOB)'); c.commit()",
                      args: [profile.appendingPathComponent("Cookies").path])
        let original = LogicalStateScripts.backup(dir: shareDir.path)
        let source = LogicalStateScripts.sourceDiskFull, failed = LogicalStateScripts.verifyFailed
        func check(_ command: [String], _ expected: Int32, _ label: String) throws {
            XCTAssertEqual(try runShell(command).code, expected, label)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shareDir.path), [], label)
            XCTAssertEqual(try stages(in: guestHome), [], label)
        }
        for (code, expected) in [("ENOSPC", source), ("EIO", failed)] {
            try check(inject("""
            import errno, shutil
            def copy2(*args, **kwargs):
                raise OSError(errno.\(code), "simulated")
            shutil.copy2 = copy2
            """, after: stageMarker, in: original), expected, "copy \(code)")
        }
        for (code, expected) in [("ENOSPC", LogicalStateScripts.hostDiskFull), ("EIO", failed)] {
            try check(inject("""
            import errno, io
            class Full(io.FileIO):
                def write(self, data):
                    raise OSError(errno.\(code), "simulated")
            io.FileIO = Full
            """, after: "pack_tgz() {\n  python3 -I - \"$1\" \"$2\" \"$3\" <<'PY'\n", in: original), expected, "share \(code)")
        }
        for (tool, message) in [("mktemp", "No space left on device"), ("cp", "No space left on device"),
                                ("sqlite3", "Error: database or disk is full")] {
            for (text, expected) in [(message, source), ("Input/output error", failed)] {
                var command = original
                command[2] = "\(tool)() { echo '\(tool): \(text)' >&2; return 1; }\n" + command[2]
                try check(command, expected, "\(tool): \(text)")
            }
        }
        for (text, expected) in [("No space left on device", LogicalStateScripts.hostDiskFull), ("Input/output error", failed)] {
            var command = original
            command[2] = "mv() { echo 'mv: \(text)' >&2; return 1; }\n" + command[2]
            XCTAssertEqual(try runShell(command).code, expected, "mv: \(text)")
            command = original
            command[2] = "broken() { echo 'printf: \(text)' >&2; return 1; }\n"
                + command[2].replacingOccurrences(of: "/usr/bin/printf", with: "broken")
            XCTAssertNotEqual(command[2].range(of: "broken '"), nil)
            XCTAssertEqual(try runShell(command).code, expected, "manifest: \(text)")
        }
        XCTAssertEqual(try runShell(original).code, 0)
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
        let marker = "python3 -I - \"$HOME/.claude\" \"$CLAUDE_STAGE/.claude\" <<'PY' || STATUS=$?\n"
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

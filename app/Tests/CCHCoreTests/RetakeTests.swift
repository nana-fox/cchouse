import Darwin
import XCTest
@testable import CCHCore

/// m1-retake-plan.md §1: `layout-version` marker and the refusal to touch old cchouse-cli data.
final class DataLayoutTests: XCTestCase {
    var base: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent("cch-layout-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: base) }

    func marker(_ root: URL) -> String? { try? String(contentsOf: DataLayout.marker(in: root), encoding: .utf8) }

    /// Snapshot of every path + content under `root`, to prove a refusal wrote nothing.
    func tree(_ root: URL) -> [String: Data] {
        var out: [String: Data] = [:]
        let e = fm.enumerator(at: root, includingPropertiesForKeys: nil)
        while let u = e?.nextObject() as? URL {
            out[u.path.replacingOccurrences(of: root.path, with: "")] = (try? Data(contentsOf: u)) ?? Data()
        }
        return out
    }

    func testMissingRootIsCreatedWithMarker() throws {
        let root = base.appendingPathComponent("cchouse")
        try DataLayout.prepare(root)
        XCTAssertEqual(marker(root), "3\n")
        var st = stat(); stat(root.path, &st)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        stat(DataLayout.marker(in: root).path, &st)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
    }

    func testEmptyRootGetsMarkerAndFinderLitterIsIgnored() throws {
        let root = base.appendingPathComponent("cchouse")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent(".DS_Store"))
        try DataLayout.prepare(root)
        XCTAssertEqual(marker(root)?.trimmingCharacters(in: .whitespacesAndNewlines), DataLayout.currentVersion)
    }

    func testMarkedRootIsAcceptedAndUntouched() throws {
        let root = base.appendingPathComponent("cchouse")
        try DataLayout.prepare(root)
        try fm.createDirectory(at: root.appendingPathComponent("accounts/cc01"), withIntermediateDirectories: true)
        let before = tree(root)
        try DataLayout.prepare(root)
        XCTAssertEqual(tree(root), before)
        XCTAssertNil(DataLayout.check(root))
    }

    func testLegacyInstanceEnvIsRefusedWithoutWriting() throws {
        let root = base.appendingPathComponent("cchouse")
        try fm.createDirectory(at: root.appendingPathComponent("cc01"), withIntermediateDirectories: true)
        try Data("NODE=socks5://secret\n".utf8).write(to: root.appendingPathComponent("cc01/instance.env"))
        let before = tree(root)
        XCTAssertThrowsError(try DataLayout.prepare(root)) { e in
            guard case .legacyCLI(_, let evidence)? = e as? DataLayout.Refusal else { return XCTFail("\(e)") }
            XCTAssertEqual(evidence, "cc01/instance.env")
            XCTAssertEqual("\(e)", "此目录含旧版或未知数据，请移走后重新打开。\n\(root.path)")
            XCTAssertFalse("\(e)".contains("secret"))
        }
        XCTAssertEqual(tree(root), before)
        XCTAssertNil(marker(root))
    }

    func testLegacyFrontEnvIsRefusedEvenWithMarker() throws {
        let root = base.appendingPathComponent("cchouse")
        try DataLayout.prepare(root)
        try Data("FRONT=vless://x\n".utf8).write(to: root.appendingPathComponent("front.env"))
        XCTAssertThrowsError(try DataLayout.prepare(root)) {
            guard case .legacyCLI(_, "front.env")? = $0 as? DataLayout.Refusal else { return XCTFail("\($0)") }
        }
    }

    func testNonEmptyUnmarkedRootIsRefused() throws {
        let root = base.appendingPathComponent("cchouse")
        try fm.createDirectory(at: root.appendingPathComponent("run"), withIntermediateDirectories: true)
        let before = tree(root)
        XCTAssertThrowsError(try DataLayout.prepare(root)) {
            guard case .unmarked? = $0 as? DataLayout.Refusal else { return XCTFail("\($0)") }
            XCTAssertEqual("\($0)", "此目录含旧版或未知数据，请移走后重新打开。\n\(root.path)")
        }
        XCTAssertEqual(tree(root), before)
    }

    func testUnknownVersionAndFileRootAreRefused() throws {
        let root = base.appendingPathComponent("cchouse")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = DataLayout.marker(in: root)
        for version in ["1", "2", "", "4"] {
            let bytes = Data((version + "\n").utf8)
            try bytes.write(to: marker)
            XCTAssertThrowsError(try DataLayout.prepare(root)) {
                guard case .unsupportedVersion? = $0 as? DataLayout.Refusal else { return XCTFail("\($0)") }
            }
            XCTAssertEqual(try Data(contentsOf: marker), bytes)
        }
        let file = base.appendingPathComponent("plain")
        try Data("x".utf8).write(to: file)
        XCTAssertThrowsError(try DataLayout.prepare(file)) {
            guard case .notDirectory? = $0 as? DataLayout.Refusal else { return XCTFail("\($0)") }
        }
    }

    func testArchivableLegacyVersionAllowlist() {
        XCTAssertTrue(DataLayout.isArchivableLegacyVersion("1"))
        XCTAssertTrue(DataLayout.isArchivableLegacyVersion("2"))
        for denied in ["", "0", "3", "4", "10", "空", "1 ", " 2", "v1", "legacy"] {
            XCTAssertFalse(DataLayout.isArchivableLegacyVersion(denied), denied)
        }
    }

    func testArchiveLegacyRootMovesVersion1And2PreservingAllBytesAndHandlesCollisions() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        for version in ["1", "2"] {
            let container = base.appendingPathComponent("case-v\(version)", isDirectory: true)
            try fm.createDirectory(at: container, withIntermediateDirectories: true)
            let root = container.appendingPathComponent("cchouse", isDirectory: true)
            try fm.createDirectory(at: root.appendingPathComponent("accounts/old1"), withIntermediateDirectories: true)
            try Data((version + "\n").utf8).write(to: DataLayout.marker(in: root))
            try Data("preserve-me-\(version)\n".utf8).write(to: root.appendingPathComponent("accounts/old1/sentinel.txt"))
            let before = tree(root)

            // check() and prepare() MUST still refuse without touching anything.
            XCTAssertEqual(DataLayout.check(root), .unsupportedVersion(root: root.path, version: version))
            XCTAssertThrowsError(try DataLayout.prepare(root))
            XCTAssertEqual(tree(root), before)

            let archived = try DataLayout.archiveLegacyRoot(root, version: version, now: fixedDate)
            XCTAssertEqual(archived.deletingLastPathComponent().standardizedFileURL, container.standardizedFileURL)
            XCTAssertTrue(archived.lastPathComponent.hasPrefix("cchouse-backup-v\(version)-"), archived.lastPathComponent)
            XCTAssertEqual(tree(archived), before, "Archived legacy directory must preserve every single byte")

            // Original path is now a clean, freshly initialized layout-3 directory.
            XCTAssertNil(DataLayout.check(root))
            XCTAssertEqual(marker(root), "3\n")
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("accounts").path))
            var st = stat(); stat(root.path, &st)
            XCTAssertEqual(st.st_mode & 0o777, 0o700)

            // Re-creating a legacy directory at the same timestamp must not clobber the previous backup (even if empty!).
            try fm.removeItem(at: root)
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try Data((version + "\n").utf8).write(to: DataLayout.marker(in: root))
            try Data("second-copy\n".utf8).write(to: root.appendingPathComponent("note.txt"))
            let secondBefore = tree(root)
            // Also pre-create an empty directory at -1 to ensure RENAME_EXCL never overwrites empty sibling dirs.
            let preExistingEmpty = container.appendingPathComponent(archived.lastPathComponent + "-1", isDirectory: true)
            try fm.createDirectory(at: preExistingEmpty, withIntermediateDirectories: false)

            let secondArchived = try DataLayout.archiveLegacyRoot(root, version: version, now: fixedDate)
            XCTAssertEqual(secondArchived.lastPathComponent, archived.lastPathComponent + "-2")
            XCTAssertEqual(tree(archived), before)
            XCTAssertEqual(tree(secondArchived), secondBefore)
            XCTAssertTrue(fm.fileExists(atPath: preExistingEmpty.path))
            XCTAssertEqual(marker(root), "3\n")
        }
    }

    func testArchiveLegacyRootStrictlyRefusesFutureUnmarkedLegacyCLIAndSymlinkRoots() throws {
        // 1. Future layout version 4
        let future = base.appendingPathComponent("future", isDirectory: true)
        try fm.createDirectory(at: future, withIntermediateDirectories: true)
        try Data("4\n".utf8).write(to: DataLayout.marker(in: future))
        try Data("future-data".utf8).write(to: future.appendingPathComponent("keep"))
        let futureBefore = tree(future)
        XCTAssertThrowsError(try DataLayout.archiveLegacyRoot(future, version: "4"))
        XCTAssertThrowsError(try DataLayout.archiveLegacyRoot(future, version: "2"))
        XCTAssertEqual(tree(future), futureBefore)

        // 2. Unmarked non-empty directory
        let unmarked = base.appendingPathComponent("unmarked", isDirectory: true)
        try fm.createDirectory(at: unmarked, withIntermediateDirectories: true)
        try Data("unknown".utf8).write(to: unmarked.appendingPathComponent("data.bin"))
        let unmarkedBefore = tree(unmarked)
        XCTAssertThrowsError(try DataLayout.archiveLegacyRoot(unmarked, version: "2"))
        XCTAssertEqual(tree(unmarked), unmarkedBefore)

        // 3. Legacy cchouse-cli directory (even if it also had a layout-version file)
        let cli = base.appendingPathComponent("cli", isDirectory: true)
        try fm.createDirectory(at: cli, withIntermediateDirectories: true)
        try Data("2\n".utf8).write(to: DataLayout.marker(in: cli))
        try Data("FRONT=x\n".utf8).write(to: cli.appendingPathComponent("front.env"))
        let cliBefore = tree(cli)
        XCTAssertThrowsError(try DataLayout.archiveLegacyRoot(cli, version: "2"))
        XCTAssertEqual(tree(cli), cliBefore)

        // 4. Mismatched version parameter (directory is v2, caller passes v1)
        let v2 = base.appendingPathComponent("v2", isDirectory: true)
        try fm.createDirectory(at: v2, withIntermediateDirectories: true)
        try Data("2\n".utf8).write(to: DataLayout.marker(in: v2))
        let v2Before = tree(v2)
        XCTAssertThrowsError(try DataLayout.archiveLegacyRoot(v2, version: "1"))
        XCTAssertEqual(tree(v2), v2Before)

        // 5. Symlink pointing to a v2 directory must not be archived
        let link = base.appendingPathComponent("v2-link")
        try fm.createSymbolicLink(at: link, withDestinationURL: v2)
        XCTAssertThrowsError(try DataLayout.archiveLegacyRoot(link, version: "2"))
        XCTAssertEqual(tree(v2), v2Before)
    }

    /// An explicit CCHOUSE_HOME goes through the same guard (resolve → prepare).
    func testExplicitHomeIsGuardedToo() throws {
        let root = base.appendingPathComponent("custom")
        try fm.createDirectory(at: root.appendingPathComponent("qa01"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("qa01/instance.env"))
        let paths = CCHPaths.resolve(environment: ["CCHOUSE_HOME": root.path])
        XCTAssertEqual(paths.root, root.standardizedFileURL)
        XCTAssertThrowsError(try DataLayout.prepare(paths.root))
    }

    func testDefaultRootIsCanonical() {
        let p = CCHPaths.resolve(environment: [:])
        XCTAssertTrue(p.root.path.hasSuffix("/Library/Application Support/cchouse"), p.root.path)
        XCTAssertEqual(CCHPaths.resolve(environment: [:], devBuild: false).root, p.root)
    }

    /// The dev bundle (and its `cch`) never falls back to the release root; an explicit CCHOUSE_HOME still wins.
    func testDevBuildDefaultsToItsOwnRoot() {
        let dev = CCHPaths.resolve(environment: [:], devBuild: true)
        XCTAssertTrue(dev.root.path.hasSuffix("/Library/Application Support/cchouse-dev"), dev.root.path)
        XCTAssertNotEqual(dev.root, CCHPaths.defaultRoot().standardizedFileURL)
        XCTAssertEqual(CCHPaths.resolve(environment: ["CCHOUSE_HOME": ""], devBuild: true).root, dev.root)
        XCTAssertEqual(CCHPaths.resolve(environment: ["CCHOUSE_HOME": "/tmp/x"], devBuild: true).root.path, "/tmp/x")
        XCTAssertFalse(DevBuild.current, "the test runner is not the dev bundle")
    }

    /// A default dev root that is a symlink (live or dangling) or the release root itself is refused before use.
    func testDevRootThatLeadsToTheReleaseRootIsRefused() throws {
        let home = base.appendingPathComponent("home")
        let support = home.appendingPathComponent("Library/Application Support")
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        let release = CCHPaths.defaultRoot(home: home), dev = CCHPaths.devRoot(home: home)
        func refusal(_ env: [String: String] = [:], dev isDev: Bool = true) -> String? {
            CCHPaths.devRootRefusal(environment: env, devBuild: isDev, home: home)
        }
        XCTAssertNil(refusal(), "a missing dev root is created later")
        try fm.createSymbolicLink(at: dev, withDestinationURL: release)
        XCTAssertNotNil(refusal(), "dangling link to the missing release root")
        try fm.createDirectory(at: release, withIntermediateDirectories: true)
        XCTAssertNotNil(refusal(), "link to the release root")
        XCTAssertNil(refusal(dev: false), "the release build never looks at the dev root")
        XCTAssertNil(refusal(["CCHOUSE_HOME": "/tmp/x"]), "an explicit CCHOUSE_HOME is the user's choice")
        try fm.removeItem(at: dev)
        try fm.createSymbolicLink(at: dev, withDestinationURL: base.appendingPathComponent("elsewhere"))
        XCTAssertNotNil(refusal(), "any symlink: the dev root must be a real directory")
        try fm.removeItem(at: dev)
        try fm.createDirectory(at: dev, withIntermediateDirectories: true)
        XCTAssertNil(refusal())
    }

    func testDevBuildDetection() throws {
        XCTAssertTrue(DevBuild.detect(bundleID: "com.cchouse.app.dev", executablePath: nil))
        XCTAssertFalse(DevBuild.detect(bundleID: "com.cchouse.app", executablePath: nil))
        XCTAssertFalse(DevBuild.detect(bundleID: nil, executablePath: nil))
        // A `cch` inside a bundle takes that bundle's identifier, not its folder name.
        func app(_ name: String, id: String?) throws -> String {
            let contents = base.appendingPathComponent("\(name)/Contents")
            try fm.createDirectory(at: contents.appendingPathComponent("Resources/bin"), withIntermediateDirectories: true)
            if let id {
                let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
                try plist.write(to: contents.appendingPathComponent("Info.plist"))
            }
            return contents.appendingPathComponent("Resources/bin/cch").path
        }
        XCTAssertTrue(DevBuild.detect(bundleID: nil, executablePath: try app("cchouse-dev.app", id: "com.cchouse.app.dev")))
        XCTAssertTrue(DevBuild.detect(bundleID: nil, executablePath: try app("renamed.app", id: "com.cchouse.app.dev")))
        XCTAssertFalse(DevBuild.detect(bundleID: nil, executablePath: try app("cchouse.app", id: "com.cchouse.app")))
        XCTAssertFalse(DevBuild.detect(bundleID: nil, executablePath: try app("noplist.app", id: nil)))
        XCTAssertFalse(DevBuild.detect(bundleID: nil, executablePath: base.appendingPathComponent("cli/.build/debug/cch").path))
    }
}

final class RuntimePathsTests: XCTestCase {
    func testReservedRuntimePathsAreRootedOutsideThePublishedBase() {
        let root = URL(fileURLWithPath: "/tmp/cchouse-runtime-paths", isDirectory: true)
        let paths = CCHPaths(root: root)
        let id = UUID()
        XCTAssertEqual(paths.downloadsDir.path, root.path + "/downloads")
        XCTAssertEqual(paths.downloadsSHA256Dir.path, root.path + "/downloads/sha256")
        XCTAssertEqual(paths.downloadsPartDir.path, root.path + "/downloads/part")
        XCTAssertEqual(paths.guestBinDir.path, root.path + "/guest-bin")
        XCTAssertEqual(paths.baseStagingDir(id).path, root.path + "/run/base-staging-" + id.uuidString)
    }
}

/// Host → guest clipboard is limited by the encoded NDJSON line, not the raw text (vsock 1024).
final class ClipboardLineTests: XCTestCase {
    func encodedSize(_ t: String) throws -> Int {
        try GuestProtocol.Request.clipboardSet(t).line(id: GuestProtocol.maxRequestID).count
    }

    func testEscapeHeavyPayloadUnderRawLimitIsRejected() throws {
        // 300 KiB of control characters → each becomes \u00XX (6 bytes): ~1.8 MiB encoded.
        let ctl = String(repeating: "\u{01}", count: 300 * 1024)
        XCTAssertLessThan(ctl.utf8.count, GuestProtocol.clipboardMax)
        XCTAssertGreaterThan(try encodedSize(ctl), GuestProtocol.clipboardMax)
        XCTAssertFalse(GuestProtocol.clipboardLineFits(ctl))
        XCTAssertFalse(ClipboardPolicy.fitsHostToGuest(ctl))
        XCTAssertNotNil(GuestProtocol.Request.clipboardSet(ctl).validate())

        // Quotes and backslashes double.
        let quotes = String(repeating: #"\""#, count: 300 * 1024)
        XCTAssertGreaterThan(try encodedSize(quotes), GuestProtocol.clipboardMax)
        XCTAssertFalse(GuestProtocol.clipboardLineFits(quotes))
    }

    func testBoundaryIsTheEncodedLine() throws {
        // Find the largest all-quote payload whose line fits; one more character must not fit.
        let overhead = try encodedSize("")
        let n = (GuestProtocol.clipboardMax - overhead) / 2
        let fits = String(repeating: "\"", count: n)
        XCTAssertLessThanOrEqual(try encodedSize(fits), GuestProtocol.clipboardMax)
        XCTAssertTrue(GuestProtocol.clipboardLineFits(fits))
        XCTAssertFalse(GuestProtocol.clipboardLineFits(fits + "\""))
        // Plain ASCII close to 1 MiB: raw fits but the JSON envelope pushes it over.
        let ascii = String(repeating: "a", count: GuestProtocol.clipboardMax - 10)
        XCTAssertFalse(GuestProtocol.clipboardLineFits(ascii))
        XCTAssertTrue(GuestProtocol.clipboardLineFits(String(repeating: "a", count: GuestProtocol.clipboardMax - overhead)))
    }

    func testEveryAcceptedLineIsFarBelowVsockLimit() throws {
        for t in ["", "hello", String(repeating: "中", count: 300_000), String(repeating: "\u{7}\\\"\n", count: 40_000)] {
            if GuestProtocol.clipboardLineFits(t) {
                let size = try encodedSize(t)
                XCTAssertLessThanOrEqual(size, GuestProtocol.clipboardMax)
                XCTAssertLessThan(size, GuestProtocol.maxLine)
            }
        }
    }

    func testBridgeRefusesEscapeHeavyText() {
        var b = ClipboardBridge()
        let id = AccountID("cc01")!
        let ctx = ClipboardPolicy.Context(syncEnabled: true, appActive: true, windowKey: true, isSelectedAccount: true, browserVisible: true)
        let ctl = String(repeating: "\u{01}", count: 300 * 1024)
        XCTAssertEqual(b.hostPush(for: id, context: ctx, guestConnected: true, changeCount: 1, text: { ctl }), .tooLarge)
        if case .send = b.hostPush(for: id, context: ctx, guestConnected: true, changeCount: 2, text: { "ok" }) {} else { XCTFail() }
    }
}

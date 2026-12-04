import CCHCore
import CryptoKit
import Darwin
import Foundation
import Security
import XCTest
@testable import CCHouseKit

/// v0.1.8 official-base trust contract:
/// - Only built-in official HTTPS download and same-SHA-256 offline file import are accepted.
/// - Mirror URLs, directory imports, missing official pin, and wrong digests are refused with old base preserved.
/// - Offline file import hands the pin to BaseInstaller, which refuses a mismatch before zstd / tar run.
/// - Issue #37 failure copy guides to real retry / official file import controls (no mirror copy).
/// - Issue #62 resume first-line progress uses public URLSession progress, or explicitly states confirming when unknown.
@MainActor
final class OfficialBaseTrustTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for r in roots { try? FileManager.default.removeItem(at: r) }
        roots = []
        super.tearDown()
    }

    private func makeRoot(_ tag: String = "trust") -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-\(tag)-\(UUID().uuidString)")
        roots.append(root)
        return root
    }

    private func preparedRoot(_ tag: String = "trust") throws -> URL {
        let root = makeRoot(tag)
        try DataLayout.prepare(root)
        return root
    }

    private static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 30, _ done: @escaping @MainActor () -> Bool) {
        let reached = expectation(description: what)
        let poll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated { if done() { reached.fulfill() } }
        }
        wait(for: [reached], timeout: timeout)
        poll.invalidate()
    }

    /// Creates a stand-in base directory (disk + efi + manifest).
    private func makeBaseDir(in parent: URL, version: String, capabilities: [GuestCapability] = Array(BaseManifest.required),
                             diskSize: Int = 64 * 1024, diskFill: UInt8 = 7) throws -> URL {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let disk = Data(repeating: diskFill, count: diskSize)
        let efi = Data("efi-\(version)".utf8)
        try disk.write(to: parent.appendingPathComponent(BaseInstaller.diskName))
        try efi.write(to: parent.appendingPathComponent(BaseInstaller.efiName))
        let manifest: [String: Any] = [
            "name": "debian13-arm64",
            "version": version,
            "capabilities": capabilities.map(\.rawValue).sorted(),
            "disk": ["sha256": Self.hex(disk), "size_bytes": disk.count],
            "efi": ["sha256": Self.hex(efi)],
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: parent.appendingPathComponent(BaseInstaller.manifestName))
        return parent
    }

    /// Creates a real tar (or tar.zst) archive from a base directory and returns (url, sha256).
    private func makeArchive(from baseDir: URL, compressed: Bool, name: String) throws -> (URL, String) {
        let dir = makeRoot("archive")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tarURL = dir.appendingPathComponent(name + ".tar")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cf", tarURL.path, "-C", baseDir.path,
                         BaseInstaller.diskName, BaseInstaller.efiName, BaseInstaller.manifestName]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0, "tar failed")
        if !compressed {
            let data = try Data(contentsOf: tarURL)
            return (tarURL, Self.hex(data))
        }
        let zstURL = dir.appendingPathComponent(name + ".tar.zst")
        let zstd = Process()
        zstd.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        zstd.arguments = ["zstd", "-q", "-f", "-o", zstURL.path, tarURL.path]
        try zstd.run()
        zstd.waitUntilExit()
        XCTAssertEqual(zstd.terminationStatus, 0, "zstd failed")
        let data = try Data(contentsOf: zstURL)
        return (zstURL, Self.hex(data))
    }

    /// Creates a >2 MiB valid tar.zst archive (incompressible random-ish disk payload so zstd output > 2 MiB)
    /// for real RangeOrigin stall/resume tests.
    private func makeLargeZstArchive(version: String) throws -> (URL, Data, String) {
        let dir = makeRoot("large-src")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var bytes = [UInt8](repeating: 0, count: 3 << 20)
        XCTAssertEqual(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes), errSecSuccess)
        let disk = Data(bytes)
        let efi = Data("efi-\(version)".utf8)
        try disk.write(to: dir.appendingPathComponent(BaseInstaller.diskName))
        try efi.write(to: dir.appendingPathComponent(BaseInstaller.efiName))
        let manifest: [String: Any] = [
            "name": "debian13-arm64",
            "version": version,
            "capabilities": BaseManifest.required.map(\.rawValue).sorted(),
            "disk": ["sha256": Self.hex(disk), "size_bytes": disk.count],
            "efi": ["sha256": Self.hex(efi)],
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: dir.appendingPathComponent(BaseInstaller.manifestName))
        let (url, sha) = try makeArchive(from: dir, compressed: true, name: "large-base")
        let data = try Data(contentsOf: url)
        XCTAssertGreaterThan(data.count, 2 << 20, "archive must exceed RangeOrigin head (1 MiB)")
        return (url, data, sha)
    }

    /// Seeds an existing installed base in `root/base` and returns its manifest bytes + disk inode.
    private func seedInstalledBase(in root: URL, version: String = "old-installed",
                                   capabilities: [GuestCapability] = Array(BaseManifest.required)) throws -> (Data, UInt64) {
        let baseDir = CCHPaths(root: root).baseDir
        _ = try makeBaseDir(in: baseDir, version: version, capabilities: capabilities, diskFill: 3)
        let manifest = try Data(contentsOf: baseDir.appendingPathComponent(BaseInstaller.manifestName))
        var st = stat()
        XCTAssertEqual(stat(baseDir.appendingPathComponent(BaseInstaller.diskName).path, &st), 0)
        return (manifest, st.st_ino)
    }

    private func assertBaseUnchanged(in root: URL, manifest: Data, diskInode: UInt64,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        let baseDir = CCHPaths(root: root).baseDir
        let current = try Data(contentsOf: baseDir.appendingPathComponent(BaseInstaller.manifestName))
        XCTAssertEqual(current, manifest, "existing base manifest was modified", file: file, line: line)
        var st = stat()
        XCTAssertEqual(stat(baseDir.appendingPathComponent(BaseInstaller.diskName).path, &st), 0, file: file, line: line)
        XCTAssertEqual(st.st_ino, diskInode, "existing base disk inode changed", file: file, line: line)
    }

    // MARK: 0. The shipped pin (official v0.1.8-base) is what a release build downloads

    func testShippedOfficialPinIsReadyToDownload() throws {
        XCTAssertEqual(OfficialBaseFixture.url,
                       "https://github.com/nana-fox/cchouse/releases/download/v0.1.8-base/cchouse-base-v0.1.8-base-arm64.tar.zst")
        XCTAssertEqual(OfficialBaseFixture.sha256, "8bf8a2b6ea2ca3d6e32414d7c0a386315be9a0c0ed9fe27233fc411e4ba10175")
        let setup = BaseSetup(store: AccountStore(paths: CCHPaths(root: makeRoot("shipped"))),
                              officialURL: OfficialBaseFixture.url, officialSHA256: OfficialBaseFixture.sha256,
                              officialSizeMB: OfficialBaseFixture.sizeMB) { _ in }
        XCTAssertNil(setup.downloadProblem)
    }

    // MARK: 1. Missing pin refused, old base preserved

    func testMissingOfficialPinRefusesDownloadAndImportAndPreservesOldBase() throws {
        let root = try preparedRoot("no-pin")
        let (oldManifest, oldInode) = try seedInstalledBase(in: root)
        let src = try makeBaseDir(in: makeRoot("src"), version: "candidate")
        let (archiveURL, _) = try makeArchive(from: src, compressed: true, name: "candidate")

        let setup = BaseSetup(store: AccountStore(paths: CCHPaths(root: root))) { _ in
            XCTFail("must not install when official pin is missing")
        }
        XCTAssertNotNil(setup.downloadProblem, "missing official pin must be rejected")
        setup.startDownload(resume: true)
        XCTAssertFalse(setup.isWorking, "must not start download without pinned official source")
        XCTAssertEqual(setup.phase, .idle)

        setup.importItem(archiveURL)
        waitUntil("missing-pin import settles") { !setup.isWorking }
        guard case .failed(let msg, _) = setup.state else {
            return XCTFail("expected missing-pin import to fail, got \(setup.state)")
        }
        XCTAssertTrue(msg.contains("官方") || msg.contains("校验"), msg)
        try assertBaseUnchanged(in: root, manifest: oldManifest, diskInode: oldInode)
    }

    // MARK: 2. Wrong digest offline import refused before unpacking, old base preserved

    func testWrongDigestOfflineImportRefusesBeforeUnpackingAndPreservesOldBase() throws {
        let root = try preparedRoot("wrong-sha")
        let (oldManifest, oldInode) = try seedInstalledBase(in: root)

        // Deliberately not a valid zstd/tar stream: if BaseInstaller unpacked before hashing, we'd see a format error.
        let badFile = makeRoot("bad").appendingPathComponent("not-an-archive.tar.zst")
        try FileManager.default.createDirectory(at: badFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("this is not zstd or tar".utf8).write(to: badFile)

        let pinnedSHA = String(repeating: "a", count: 64)
        let setup = BaseSetup(store: AccountStore(paths: CCHPaths(root: root)),
                              officialURL: "https://github.com/nana-fox/cchouse/releases/download/v0.1.8/cchouse-base.tar.zst",
                              officialSHA256: pinnedSHA) { _ in
            XCTFail("wrong-digest archive must never install")
        }
        setup.importItem(badFile)
        var phases: [BaseSetup.Phase] = []
        waitUntil("wrong-digest import fails") {
            if phases.last != setup.phase { phases.append(setup.phase) }
            return !setup.isWorking
        }
        XCTAssertFalse(phases.contains(.extracting), "must refuse before unpacking: \(phases)")
        XCTAssertFalse(phases.contains(.verifying), "must refuse before verifying extracted files: \(phases)")
        XCTAssertFalse(phases.contains(.installing), "must refuse before installing: \(phases)")
        guard case .failed(let msg, let detail) = setup.state else {
            return XCTFail("expected failure, got \(setup.state)")
        }
        XCTAssertTrue(msg.contains("没有做任何改动") || msg.contains("未做任何改动"), msg)
        XCTAssertTrue(msg.contains("校验") || (detail?.contains("SHA-256") ?? false), "\(msg) / \(detail ?? "")")
        try assertBaseUnchanged(in: root, manifest: oldManifest, diskInode: oldInode)

        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: CCHPaths(root: root).runDir.path)) ?? []
        XCTAssertEqual(leftovers.filter { $0.hasPrefix(BaseInstaller.downloadPrefix) || $0.hasPrefix(BaseInstaller.stagingPrefix) }, [],
                       "staging must be cleaned up")
    }

    // MARK: 3. Directory import refused, old base preserved

    func testDirectoryImportIsRefusedAndPreservesOldBase() throws {
        let root = try preparedRoot("dir-refused")
        let (oldManifest, oldInode) = try seedInstalledBase(in: root)
        let dirSrc = try makeBaseDir(in: makeRoot("dir-src"), version: "unpacked-dir")

        let setup = BaseSetup(store: AccountStore(paths: CCHPaths(root: root)),
                              officialURL: "https://github.com/nana-fox/cchouse/releases/download/v0.1.8/cchouse-base.tar.zst",
                              officialSHA256: String(repeating: "b", count: 64)) { _ in
            XCTFail("directory import must never install")
        }
        setup.importItem(dirSrc)
        XCTAssertFalse(setup.isWorking)
        guard case .failed(let msg, _) = setup.state else {
            return XCTFail("expected directory import refusal, got \(setup.state)")
        }
        XCTAssertTrue(msg.contains("文件夹") || msg.contains("压缩包"), msg)
        try assertBaseUnchanged(in: root, manifest: oldManifest, diskInode: oldInode)

        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/BaseSetup.swift").standardizedFileURL, encoding: .utf8)
        XCTAssertTrue(src.contains("panel.canChooseDirectories = false"), "NSOpenPanel must disable directory selection")
        XCTAssertFalse(src.contains("installDirectory("), "BaseSetup must not call BaseInstaller.installDirectory")
    }

    // MARK: 5. Pinned official archive download & resume + #62 public progress first line

    func testSmallPositiveDownloadProgressDoesNotRoundToZero() {
        for offset: Int64 in [1, 250_000, 500_000] {
            let detail = DownloadProgress.detail(received: offset, total: 3_000_000, bytesPerSecond: 0)
            XCTAssertEqual(BaseSetupView.progressStatus(title: "正在继续下载…", detail: detail),
                           "<1 / 3 MB · 0.0 MB/s", "saved offset: \(offset) bytes")
        }
        XCTAssertEqual(DownloadProgress.detail(received: 250_000, total: nil, bytesPerSecond: 1_260_000),
                       "<1 / — MB · 1.3 MB/s")
        XCTAssertEqual(DownloadProgress.detail(received: 0, total: 3_000_000, bytesPerSecond: 0),
                       "0 / 3 MB · 0.0 MB/s")
        XCTAssertEqual(DownloadProgress.detail(received: 500_001, total: 3_000_000, bytesPerSecond: 0),
                       "1 / 3 MB · 0.0 MB/s")
    }

    func testPinnedOfficialArchiveDownloadAndResumeUsesPublicProgress() throws {
        let root = try preparedRoot("resume-real")
        let (_, archiveData, archiveSHA) = try makeLargeZstArchive(version: "v018-real-zst")
        let origin = try RangeOrigin(body: archiveData, head: 1 << 20, afterHead: .stall)
        addTeardownBlock { origin.stop() }

        let first = BaseSetup(store: AccountStore(paths: CCHPaths(root: root)),
                              officialURL: origin.url, officialSHA256: archiveSHA, officialSizeMB: 3) { _ in }
        first.allowsLoopbackHTTPForTesting = true
        XCTAssertNil(first.downloadProblem)
        first.startDownload(resume: true)
        waitUntil("first transfer receives bytes") { first.phase == .downloading }
        first.cancel()
        XCTAssertTrue(first.downloadPaused)
        waitUntil("URLSession produces resume data") { first.resumable != nil }

        let saved = try XCTUnwrap(BaseResume.load(runDir: CCHPaths(root: root).runDir))
        let savedBytes = try XCTUnwrap(saved.receivedBytes, "#62: receivedBytes must come from public URLSession progress")
        XCTAssertGreaterThan(savedBytes, 0)
        XCTAssertLessThanOrEqual(savedBytes, Int64(origin.head))

        // Relaunch and resume: the very first working state must show non-zero resumed MB, never 0 MB.
        var installedVersion: String?
        let relaunched = BaseSetup(store: AccountStore(paths: CCHPaths(root: root)),
                                   officialURL: origin.url, officialSHA256: archiveSHA, officialSizeMB: 3) { release in
            installedVersion = release.version
        }
        relaunched.allowsLoopbackHTTPForTesting = true
        relaunched.startDownload(resume: true)
        guard case .working(let firstTitle, let firstDetail, _) = relaunched.state else {
            return XCTFail("expected working state on resume, got \(relaunched.state)")
        }
        XCTAssertEqual(firstTitle, "正在继续下载…")
        let detail = try XCTUnwrap(firstDetail)
        XCTAssertEqual(detail, DownloadProgress.detail(received: savedBytes, total: Int64(3 * (1 << 20)), bytesPerSecond: 0))
        XCTAssertFalse(detail.hasPrefix("0 / "), "first line must not show 0 MB when resumed offset is known: \(detail)")

        waitUntil("resumed download installs real archive", timeout: 60) { !relaunched.isWorking }
        XCTAssertEqual(installedVersion, "v018-real-zst")
        XCTAssertEqual(origin.requests.count, 2)
        XCTAssertNil(origin.requests.first?.range)
        let range = origin.requests.last?.range ?? ""
        XCTAssertTrue(range.hasPrefix("bytes=") && range.hasSuffix("-"), range)
        let offset = Int(range.dropFirst(6).dropLast()) ?? 0
        XCTAssertGreaterThan(offset, 0)
        XCTAssertFalse(relaunched.downloadPaused)
        XCTAssertEqual(AccountStore(paths: CCHPaths(root: root)).baseArchiveSHA256, archiveSHA)
    }

    // MARK: 6. #62 unknown resume offset explicitly states confirming

    func testResumeWithUnknownOffsetExplicitlyStatesConfirming() throws {
        let root = try preparedRoot("unknown-offset")
        let (_, archiveData, archiveSHA) = try makeLargeZstArchive(version: "v018-unknown-offset")
        let origin = try RangeOrigin(body: archiveData, head: 1 << 20, afterHead: .stall)
        addTeardownBlock { origin.stop() }

        let first = BaseSetup(store: AccountStore(paths: CCHPaths(root: root)),
                              officialURL: origin.url, officialSHA256: archiveSHA, officialSizeMB: 3) { _ in }
        first.allowsLoopbackHTTPForTesting = true
        first.startDownload(resume: true)
        waitUntil("first transfer receives bytes") { first.phase == .downloading }
        first.cancel()
        waitUntil("URLSession produces real resume data") { first.resumable != nil }

        // Simulate a legacy/unknown-offset resume record by clearing receivedBytes while keeping real resumeData.
        let runDir = CCHPaths(root: root).runDir
        var point = try XCTUnwrap(BaseResume.load(runDir: runDir))
        point.receivedBytes = nil
        try point.save(runDir: runDir)

        var installedVersion: String?
        let relaunched = BaseSetup(store: AccountStore(paths: CCHPaths(root: root)),
                                   officialURL: origin.url, officialSHA256: archiveSHA, officialSizeMB: 3) { release in
            installedVersion = release.version
        }
        relaunched.allowsLoopbackHTTPForTesting = true
        XCTAssertNotNil(relaunched.resumable)
        relaunched.startDownload(resume: true)
        guard case .working(let title, let detail, _) = relaunched.state else {
            return XCTFail("expected working state, got \(relaunched.state)")
        }
        XCTAssertEqual(title, "正在继续下载…")
        XCTAssertEqual(detail, "正在确认已下载进度…")
        XCTAssertEqual(BaseSetupView.progressStatus(title: title, detail: detail), "正在确认已下载进度…")

        waitUntil("unknown-offset resume completes and installs", timeout: 60) { !relaunched.isWorking }
        XCTAssertEqual(installedVersion, "v018-unknown-offset")
    }

    // MARK: 7. Legacy .tar and upgrading old base via pinned offline file import

    func testLegacyTarAndOldBaseUpgradeViaPinnedOfflineFileImport() throws {
        let root = try preparedRoot("legacy-import")
        // Seed an outdated old base lacking claude_cache.
        _ = try seedInstalledBase(in: root, version: "old-v010", capabilities: [.shareBind, .netmodeDHCP, .displayScale])
        let store = AccountStore(paths: CCHPaths(root: root))
        XCTAssertFalse(store.baseCapabilities.isSuperset(of: BaseManifest.required))

        // Create a legacy uncompressed .tar archive and import it with matching official pin.
        let tarSrc = try makeBaseDir(in: makeRoot("tar-src"), version: "v018-from-tar", diskFill: 9)
        let (tarURL, tarSHA) = try makeArchive(from: tarSrc, compressed: false, name: "legacy-base")

        var installed: BaseManifest.Release?
        let setup = BaseSetup(store: store,
                              officialURL: "https://github.com/nana-fox/cchouse/releases/download/v0.1.8/cchouse-base.tar",
                              officialSHA256: tarSHA) { release in
            installed = release
        }
        setup.importItem(tarURL)
        waitUntil("legacy tar import finishes", timeout: 30) { !setup.isWorking }
        XCTAssertEqual(installed?.version, "v018-from-tar")
        XCTAssertTrue(store.baseCapabilities.isSuperset(of: BaseManifest.required))
        XCTAssertEqual(store.baseArchiveSHA256, tarSHA)

        // Also import a pinned .tar.zst over the installed base.
        let zstSrc = try makeBaseDir(in: makeRoot("zst-src"), version: "v018-from-zst", diskFill: 11)
        let (zstURL, zstSHA) = try makeArchive(from: zstSrc, compressed: true, name: "official-base")
        var installedZst: BaseManifest.Release?
        let setup2 = BaseSetup(store: store,
                               officialURL: "https://github.com/nana-fox/cchouse/releases/download/v0.1.8/cchouse-base.tar.zst",
                               officialSHA256: zstSHA) { release in
            installedZst = release
        }
        setup2.importItem(zstURL)
        waitUntil("zst import finishes", timeout: 30) { !setup2.isWorking }
        XCTAssertEqual(installedZst?.version, "v018-from-zst")
        XCTAssertEqual(store.baseArchiveSHA256, zstSHA)
    }

    // MARK: 8. Issue #37 failure guidance: no mirror copy, guides to real retry / official file import

    func testIssue37FailureGuidanceHasNoMirrorAndGuidesToOfficialFile() {
        let cases: [BaseDownload.Failure] = [
            .download(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)),
            .download(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)),
            .download(NSError(domain: NSURLErrorDomain, code: NSURLErrorDNSLookupFailed)),
            .http(404),
            .http(410),
            .insecureRedirect("http://example.com/base.tar.zst"),
        ]
        for err in cases {
            guard case .failed(let msg, _) = BaseSetup.failure(err, resumable: false) else {
                XCTFail("expected failure for \(err)"); continue
            }
            XCTAssertFalse(msg.contains("镜像"), "must not reference removed mirror URL: \(msg)")
            XCTAssertFalse(msg.contains("高级选项"), "must not reference old label: \(msg)")
            XCTAssertTrue(msg.contains("其他来源"), "must point to real UI entry: \(msg)")
            XCTAssertTrue(msg.contains("从文件导入…"), "must point to real import button: \(msg)")
            XCTAssertTrue(msg.contains("官方"), "must specify official file: \(msg)")
        }
    }

    // MARK: 9. Real official archive install & wrong-pin refusal (via CCH_OFFICIAL_BASE_ARCHIVE + CCH_OFFICIAL_BASE_SHA256)

    private func realOfficialArchiveFixture() throws -> (URL, String) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CCH_OFFICIAL_BASE_ARCHIVE"], !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("CCH_OFFICIAL_BASE_ARCHIVE not set")
        }
        guard let rawPin = env["CCH_OFFICIAL_BASE_SHA256"],
              let pin = BaseManifest.normalizeSHA256(rawPin) else {
            throw XCTSkip("CCH_OFFICIAL_BASE_SHA256 not set")
        }
        return (URL(fileURLWithPath: path), pin)
    }

    func testRealOfficialArchiveOfflineImportInstallsAndVerifiesPin() throws {
        let (archiveURL, pin) = try realOfficialArchiveFixture()
        let root = try preparedRoot("real-official-install")
        let store = AccountStore(paths: CCHPaths(root: root))
        var installed: BaseManifest.Release?
        let setup = BaseSetup(store: store,
                              officialURL: "https://github.com/nana-fox/cchouse/releases/download/v0.1.5/\(archiveURL.lastPathComponent)",
                              officialSHA256: pin) { release in
            installed = release
        }
        setup.importItem(archiveURL)
        waitUntil("real official archive installs", timeout: 240) { !setup.isWorking }
        let release = try XCTUnwrap(installed, "expected real official archive to install, state=\(setup.state)")
        XCTAssertTrue(store.baseAvailable)
        XCTAssertTrue(store.baseCapabilities.isSuperset(of: BaseManifest.required),
                      "installed real base must satisfy required capabilities: \(release.capabilities)")
        XCTAssertEqual(store.baseArchiveSHA256, pin)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: CCHPaths(root: root).runDir.path)) ?? []
        XCTAssertEqual(leftovers.filter { $0.hasPrefix(BaseInstaller.downloadPrefix) || $0.hasPrefix(BaseInstaller.stagingPrefix) }, [])
    }

    func testRealOfficialArchiveWrongPinRefusesBeforeUnpackingAndPreservesOldBase() throws {
        let (archiveURL, pin) = try realOfficialArchiveFixture()
        let root = try preparedRoot("real-official-wrong-pin")
        let (oldManifest, oldInode) = try seedInstalledBase(in: root, version: "keep-old-real")
        let wrongPin = (pin.hasPrefix("0") ? "1" : "0") + String(pin.dropFirst())
        let store = AccountStore(paths: CCHPaths(root: root))
        let setup = BaseSetup(store: store,
                              officialURL: "https://github.com/nana-fox/cchouse/releases/download/v0.1.5/\(archiveURL.lastPathComponent)",
                              officialSHA256: wrongPin) { _ in
            XCTFail("real official archive with wrong pin must never install")
        }
        setup.importItem(archiveURL)
        var phases: [BaseSetup.Phase] = []
        waitUntil("real official archive wrong-pin refused", timeout: 120) {
            if phases.last != setup.phase { phases.append(setup.phase) }
            return !setup.isWorking
        }
        XCTAssertFalse(phases.contains(.extracting), "must refuse before unpacking: \(phases)")
        XCTAssertFalse(phases.contains(.verifying), "must refuse before verifying: \(phases)")
        XCTAssertFalse(phases.contains(.installing), "must refuse before installing: \(phases)")
        guard case .failed(let msg, let detail) = setup.state else {
            return XCTFail("expected wrong-pin refusal, got \(setup.state)")
        }
        XCTAssertTrue(msg.contains("没有做任何改动"), msg)
        XCTAssertTrue(detail?.contains("SHA-256") ?? false, detail ?? "")
        try assertBaseUnchanged(in: root, manifest: oldManifest, diskInode: oldInode)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: CCHPaths(root: root).runDir.path)) ?? []
        XCTAssertEqual(leftovers.filter { $0.hasPrefix(BaseInstaller.downloadPrefix) || $0.hasPrefix(BaseInstaller.stagingPrefix) }, [])
    }
}

import CCHCore
import CryptoKit
import XCTest
@testable import CCHouseKit

/// Issue #24: a 「取消下载」 the user clicked is remembered (per data root, 0600 atomic file under run/),
/// so relaunching the app does not start the download again by itself; an accidental interruption
/// (network loss, crash) is not a cancel and still auto-resumes.
@MainActor
final class Issue24BaseDownloadCancelTests: XCTestCase {
    private let url = "https://127.0.0.1:9/cchouse-base.tar.zst"
    private var roots: [URL] = []

    override func tearDown() {
        for r in roots { try? FileManager.default.removeItem(at: r) }
        roots = []
        super.tearDown()
    }

    private func makeRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-issue24-\(UUID().uuidString)")
        roots.append(root)
        return root
    }

    /// A BaseSetup on `root` as the app builds it at launch (same data root = "after a relaunch").
    private func launch(_ root: URL) -> BaseSetup {
        let setup = BaseSetup(store: AccountStore(paths: CCHPaths(root: root))) { _ in }
        setup.url = url
        setup.sha256 = ""
        return setup
    }

    private func runDir(_ root: URL) -> URL { CCHPaths(root: root).runDir }

    private func resumePoint(bytes: Int64 = 42 << 20) throws -> BaseResume {
        let data = try PropertyListSerialization.data(fromPropertyList: ["NSURLSessionResumeBytesReceived": bytes],
                                                      format: .binary, options: 0)
        return BaseResume(url: url, expectedSHA256: nil, resumeData: data, receivedBytes: bytes)
    }

    // MARK: manual cancel is remembered

    /// Cancelled while still connecting (no resume data yet): the next launch must not auto-start.
    func testCancelWhileConnectingIsRememberedAcrossRelaunch() throws {
        let root = makeRoot()
        let first = launch(root)
        XCTAssertFalse(first.userCancelledDownload)
        first.startDownload(resume: true)
        XCTAssertEqual(first.phase, .connecting)
        first.cancel()
        XCTAssertTrue(first.userCancelledDownload, "the cancel is recorded synchronously, without waiting for resume data")

        let marker = BaseDownloadCancel.file(runDir: runDir(root))
        var st = stat()
        XCTAssertEqual(stat(marker.path, &st), 0, "marker persisted under the data root's run/")
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let relaunched = launch(root)
        XCTAssertTrue(relaunched.userCancelledDownload)
        XCTAssertFalse(relaunched.autoStartDownload(), "a user cancel is never undone by a relaunch")
        XCTAssertFalse(relaunched.isWorking)
        XCTAssertEqual(relaunched.state, .idle)
    }

    /// The resume point arrives after cancel() returned: it is still saved, and the cancel mark stays.
    func testLateResumeDataKeepsCancelMarkAndOffersContinue() throws {
        let root = makeRoot()
        let first = launch(root)
        first.startDownload(resume: true)
        first.cancel()
        let late = BaseDownload(url: URL(string: url)!, destination: runDir(root).appendingPathComponent("x.part"))
        first.storeResumePoint(try resumePoint(), from: late)
        XCTAssertTrue(first.userCancelledDownload)

        let relaunched = launch(root)
        XCTAssertTrue(relaunched.userCancelledDownload)
        XCTAssertEqual(relaunched.resumable?.receivedBytes, 42 << 20, "「继续下载（已下载 42 MB）」 is offered")
        XCTAssertFalse(relaunched.autoStartDownload())
        XCTAssertFalse(relaunched.isWorking)
    }

    /// A stale resume point from an earlier (cancelled) transfer must not overwrite the running download's.
    func testStaleResumeDataIgnoredWhileAnotherDownloadRuns() throws {
        let root = makeRoot()
        let setup = launch(root)
        setup.startDownload(resume: false)
        let stale = BaseDownload(url: URL(string: url)!, destination: runDir(root).appendingPathComponent("y.part"))
        setup.storeResumePoint(try resumePoint(), from: stale)
        XCTAssertNil(BaseResume.load(runDir: runDir(root)))
        setup.cancel()
    }

    // MARK: the mark is cleared by the user's own choices

    func testUserContinueClearsTheMark() throws {
        let root = makeRoot()
        let first = launch(root)
        first.startDownload(resume: true)
        first.cancel()
        XCTAssertTrue(BaseDownloadCancel.isMarked(runDir: runDir(root)))

        let relaunched = launch(root)
        relaunched.startDownload(resume: true) // 「继续下载」 / 「开始下载」
        XCTAssertFalse(relaunched.userCancelledDownload)
        XCTAssertFalse(BaseDownloadCancel.isMarked(runDir: runDir(root)))
        relaunched.cancel()
        XCTAssertTrue(BaseDownloadCancel.isMarked(runDir: runDir(root)), "cancelling again marks again")
    }

    func testDiscardResumeClearsTheMark() throws {
        let root = makeRoot()
        let setup = launch(root)
        setup.startDownload(resume: true)
        setup.cancel()
        try resumePoint().save(runDir: runDir(root))
        setup.discardResume()
        XCTAssertFalse(setup.userCancelledDownload)
        XCTAssertFalse(BaseDownloadCancel.isMarked(runDir: runDir(root)))
        XCTAssertNil(BaseResume.load(runDir: runDir(root)))
    }

    /// A finished install (here: a real folder import of a tiny stand-in base) clears the mark.
    func testInstallCompletionClearsTheMark() throws {
        let root = makeRoot()
        try DataLayout.prepare(root)
        let setup = launch(root)
        setup.startDownload(resume: true)
        setup.cancel()
        XCTAssertTrue(setup.userCancelledDownload)

        let src = makeRoot().appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let disk = Data(repeating: 7, count: 64 * 1024), efi = Data("efi".utf8)
        try disk.write(to: src.appendingPathComponent(BaseInstaller.diskName))
        try efi.write(to: src.appendingPathComponent(BaseInstaller.efiName))
        let hex: (Data) -> String = { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
        let manifest: [String: Any] = [
            "name": "debian13-arm64", "version": "issue24", "capabilities": BaseManifest.required.map(\.rawValue).sorted(),
            "disk": ["sha256": hex(disk), "size_bytes": disk.count], "efi": ["sha256": hex(efi)],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: src.appendingPathComponent(BaseInstaller.manifestName))

        var installed: String?
        let done = expectation(description: "installed")
        let importing = BaseSetup(store: AccountStore(paths: CCHPaths(root: root))) { installed = $0.version; done.fulfill() }
        XCTAssertTrue(importing.userCancelledDownload)
        importing.importItem(src)
        wait(for: [done], timeout: 60)
        XCTAssertEqual(installed, "issue24")
        XCTAssertFalse(importing.userCancelledDownload)
        XCTAssertFalse(BaseDownloadCancel.isMarked(runDir: runDir(root)))
    }

    // MARK: accidental interruption is not a cancel

    /// Network failure (here: connection refused) keeps auto-preparation on the next launch.
    func testNetworkFailureIsNotAUserCancel() throws {
        let root = makeRoot()
        let first = launch(root)
        first.startDownload(resume: true)
        let failed = expectation(description: "download fails")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated { if case .failed = first.state { failed.fulfill() } }
        }
        wait(for: [failed], timeout: 30)
        poll.invalidate()
        XCTAssertFalse(first.userCancelledDownload)
        XCTAssertFalse(BaseDownloadCancel.isMarked(runDir: runDir(root)))

        let relaunched = launch(root)
        XCTAssertFalse(relaunched.userCancelledDownload)
        XCTAssertTrue(relaunched.autoStartDownload(), "first launch auto-preparation / resume still happens")
        XCTAssertTrue(relaunched.isWorking)
        relaunched.cancel()
    }

    /// A crash leaves a resume point but no cancel mark: auto-resume on the next launch.
    func testCrashLeftResumePointStillAutoResumes() throws {
        let root = makeRoot()
        try resumePoint().save(runDir: runDir(root))
        let relaunched = launch(root)
        XCTAssertFalse(relaunched.userCancelledDownload)
        XCTAssertNotNil(relaunched.resumable)
        XCTAssertTrue(relaunched.autoStartDownload())
        XCTAssertEqual(relaunched.state, .working(title: "正在继续下载…", detail: nil, fraction: nil))
        relaunched.cancel()
    }

    // MARK: storage & compatibility

    /// The mark is per data root (CCHOUSE_HOME), never global, and survives install-leftover sweeping.
    func testMarkIsPerDataRootAndNotSweptAsLeftover() throws {
        let a = makeRoot(), b = makeRoot()
        let setupA = launch(a)
        setupA.startDownload(resume: true)
        setupA.cancel()
        BaseInstaller.cleanLeftovers(runDir: runDir(a))
        XCTAssertTrue(launch(a).userCancelledDownload)
        XCTAssertFalse(launch(b).userCancelledDownload)
        XCTAssertFalse(BaseDownloadCancel.fileName.hasPrefix(BaseInstaller.downloadPrefix))
        XCTAssertFalse(BaseDownloadCancel.fileName.hasPrefix(BaseInstaller.stagingPrefix))
    }

    func testNoGlobalUserDefaults() throws {
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/BaseSetup.swift").standardizedFileURL, encoding: .utf8)
        XCTAssertFalse(src.contains("UserDefaults"))
    }

    /// The first screen's auto-start goes through the cancel-aware entry point.
    func testSetupViewAutoStartRespectsTheMark() throws {
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/UI/BaseSetupView.swift").standardizedFileURL, encoding: .utf8)
        let auto = try XCTUnwrap(src.range(of: "private func autoStartIfNeeded()"))
        let body = String(src[auto.upperBound...].prefix(600))
        XCTAssertTrue(body.contains("setup.autoStartDownload()"))
        XCTAssertFalse(body.contains("setup.startDownload("))
    }

    /// base-resume.plist written by v0.1.6 (no new keys) still decodes.
    func testLegacyResumePlistDecodes() throws {
        let root = makeRoot()
        let legacy: [String: Any] = ["url": url, "resumeData": Data("r".utf8), "receivedBytes": Int64(7)]
        let data = try PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0)
        try FileOps.writeAtomically(data, to: BaseResume.file(runDir: runDir(root)), mode: 0o600)
        let loaded = try XCTUnwrap(BaseResume.load(runDir: runDir(root)))
        XCTAssertEqual(loaded.receivedBytes, 7)
        XCTAssertTrue(loaded.matches(url: url, expectedSHA256: nil))
    }
}

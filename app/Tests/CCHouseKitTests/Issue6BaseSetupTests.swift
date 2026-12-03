import CCHCore
import CryptoKit
import XCTest
@testable import CCHouseKit

/// Issue #6: 偏好设置 → 运行环境 while a download / install runs; the progress sheet can be closed
/// (work continues in the background) and its hint / cancel button match the current phase.
@MainActor
final class Issue6BaseSetupTests: XCTestCase {
    private typealias Phase = BaseSetup.Phase

    // Source lint for wiring and terminology.
    private func source(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/\(path)").standardizedFileURL, encoding: .utf8)
    }

    // MARK: phases

    func testInstallStepsMapToTheirOwnPhase() {
        XCTAssertEqual(BaseSetup.phase(of: .hashing(0.3)), .hashing)
        XCTAssertEqual(BaseSetup.phase(of: .extracting(0.3)), .extracting)
        XCTAssertEqual(BaseSetup.phase(of: .copying), .copying)
        XCTAssertEqual(BaseSetup.phase(of: .verifying(0.3)), .verifying)
        XCTAssertEqual(BaseSetup.phase(of: .installing), .installing)
        XCTAssertTrue(Phase.connecting.isDownload)
        XCTAssertTrue(Phase.downloading.isDownload)
        for p in [Phase.hashing, .extracting, .copying, .verifying, .installing, .preparing, .cancelling, .idle] {
            XCTAssertFalse(p.isDownload, "\(p)")
        }
    }

    /// A real download start: the setup reports it is connecting, and cancelling returns to idle.
    func testStartDownloadIsConnectingPhase() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-issue6-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = BaseSetup(store: AccountStore(paths: CCHPaths(root: root))) { _ in }
        XCTAssertEqual(setup.phase, .idle)
        setup.url = "https://127.0.0.1:9/cchouse-base.tar.zst"
        setup.sha256 = ""
        setup.startDownload(resume: false)
        XCTAssertTrue(setup.isWorking)
        XCTAssertEqual(setup.phase, .connecting)
        XCTAssertEqual(setup.phase.statusText, "正在下载")
        setup.cancel()
        XCTAssertFalse(setup.isWorking)
        XCTAssertEqual(setup.phase, .idle)
    }

    // MARK: Issue #24 / #52: a download the user stopped stays paused

    private let pauseURL = "https://127.0.0.1:9/cchouse-base.tar.zst"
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

    /// A BaseSetup on `root` as AppModel builds it at launch (same data root = "after a relaunch").
    private func launch(_ root: URL, onInstalled: @escaping (BaseManifest.Release) -> Void = { _ in }) -> BaseSetup {
        let setup = BaseSetup(store: AccountStore(paths: CCHPaths(root: root)), onInstalled: onInstalled)
        setup.url = pauseURL
        setup.sha256 = ""
        return setup
    }

    private func runDir(_ root: URL) -> URL { CCHPaths(root: root).runDir }

    /// The setup screen as BaseSetupView derives it from a live BaseSetup (no runtime yet).
    private func screen(_ setup: BaseSetup, _ surface: Surface = .page) -> SetupScreenSpec {
        var facts = BaseSetupView.Facts(baseAvailable: false, baseOutdated: false)
        facts.hasDownloadProblem = setup.downloadProblem != nil
        facts.base = setup.state
        facts.phase = setup.phase
        facts.downloadPaused = setup.downloadPaused
        return SetupScreenSpec.derive(facts.snapshot(surface))
    }

    private func button(_ setup: BaseSetup, _ surface: Surface = .page) -> String {
        screen(setup, surface).primaryTitle(resumable: setup.resumable != nil, failed: setup.state != .idle && !setup.isWorking)
    }

    private func workingTitle(_ setup: BaseSetup) -> String? {
        if case .working(let title, _, _) = setup.state { return title }
        return nil
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 30, _ done: @escaping @MainActor () -> Bool) {
        let reached = expectation(description: what)
        let poll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated { if done() { reached.fulfill() } }
        }
        wait(for: [reached], timeout: timeout)
        poll.invalidate()
    }

    /// Cancelled while still connecting (no resume data): paused at once, 「重新下载」, and a relaunch keeps it paused.
    func testIssue24CancelWhileConnectingStaysPausedAcrossRelaunch() throws {
        let root = try preparedRoot()
        let first = launch(root)
        XCTAssertFalse(first.downloadPaused)
        XCTAssertEqual(screen(first).autoAction, .downloadBase, "a fresh data root still prepares by itself")
        first.startDownload(resume: true)
        XCTAssertEqual(first.phase, .connecting)
        XCTAssertEqual(screen(first).title, "正在准备 cchouse")
        first.cancel()
        XCTAssertTrue(first.downloadPaused, "recorded synchronously, without waiting for resume data")
        XCTAssertEqual(screen(first).title, "运行环境下载已暂停")
        XCTAssertEqual(screen(first).autoAction, .none)
        XCTAssertFalse(screen(first).newAccountEnabled)
        XCTAssertEqual(button(first), "重新下载")

        let marker = BaseDownloadPause.file(runDir: runDir(root))
        var st = stat()
        XCTAssertEqual(stat(marker.path, &st), 0, "persisted under the data root's run/")
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        BaseInstaller.cleanLeftovers(runDir: runDir(root)) // what AppModel does at launch
        XCTAssertTrue(BaseDownloadPause.isMarked(runDir: runDir(root)), "not swept as a partial download")

        let relaunched = launch(root)
        XCTAssertTrue(relaunched.downloadPaused)
        XCTAssertEqual(screen(relaunched).title, "运行环境下载已暂停")
        XCTAssertEqual(screen(relaunched).autoAction, .none, "a relaunch never undoes the user's cancel")
        XCTAssertEqual(button(relaunched), "重新下载")
        XCTAssertFalse(launch(makeRoot()).downloadPaused, "per data root, never global")
    }

    // A real URLSession against a local Range origin: the resume points below are the ones the system hands back
    // (cancel or a dropped connection), and a resume must reach the origin as `Range: bytes=N-` with N > 0.

    private func origin(_ afterHead: RangeOrigin.AfterHead) throws -> RangeOrigin {
        var bytes = [UInt8](repeating: 0, count: 4 << 20)
        for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 2_654_435_761 >> 7) }
        let o = try RangeOrigin(body: Data(bytes), head: 1 << 20, afterHead: afterHead)
        XCTAssertNotEqual(o.port, 0)
        addTeardownBlock { o.stop() }
        return o
    }

    /// A BaseSetup on a prepared data root that downloads from `origin` (relaunching = another instance on `root`).
    private func launch(_ root: URL, from origin: RangeOrigin) -> BaseSetup {
        let setup = launch(root)
        setup.allowsLoopbackHTTPForTesting = true
        setup.url = origin.url
        setup.sha256 = Self.hex(origin.body)
        XCTAssertNil(setup.downloadProblem)
        return setup
    }

    private static func hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    private func preparedRoot() throws -> URL {
        let root = makeRoot()
        try DataLayout.prepare(root)
        return root
    }

    /// The resumed transfer asked for the rest of the file (a non-zero Range within what the first request sent),
    /// ran to the end and was hashed as the full archive (it then fails only because it is not a real base).
    private func assertResumedToTheEnd(_ setup: BaseSetup, _ origin: RangeOrigin,
                                       file: StaticString = #filePath, line: UInt = #line) {
        waitUntil("resumed download finishes") { !setup.isWorking }
        XCTAssertEqual(origin.requests.count, 2, "\(origin.requests)", file: file, line: line)
        XCTAssertNil(origin.requests.first?.range, file: file, line: line)
        let range = origin.requests.last?.range ?? ""
        let offset = range.hasPrefix("bytes=") && range.hasSuffix("-") ? Int(range.dropFirst(6).dropLast()) ?? 0 : 0
        XCTAssertGreaterThan(offset, 0, "resumed, not downloaded again from zero: \(range)", file: file, line: line)
        XCTAssertLessThanOrEqual(offset, origin.head, file: file, line: line)
        XCTAssertEqual(origin.requests.last?.sent, origin.body.count - offset, file: file, line: line)
        guard case .failed(let message, _) = setup.state else {
            return XCTFail("expected the stand-in archive to be refused after hashing: \(setup.state)", file: file, line: line)
        }
        XCTAssertFalse(message.contains("没有通过校验"), "resumed bytes + saved bytes hash to the origin's file: \(message)",
                       file: file, line: line)
    }

    /// 「取消」 mid-transfer: the system's resume point arrives after cancel() and is kept; a relaunch stays paused
    /// with 「继续下载」, which continues the same file with a non-zero Range.
    func testIssue24CancelKeepsTheRealResumePointAndContinuesWithRange() throws {
        let root = try preparedRoot()
        let o = try origin(.stall)
        let first = launch(root, from: o)
        first.startDownload(resume: true)
        waitUntil("bytes arrive") { first.phase == .downloading }
        first.cancel()
        XCTAssertTrue(first.downloadPaused)
        waitUntil("URLSession hands back resume data") { first.resumable != nil }
        let point = try XCTUnwrap(BaseResume.load(runDir: runDir(root)))
        XCTAssertFalse(point.resumeData.isEmpty, "URLSession's own resume data, not a stand-in")
        XCTAssertEqual(button(first), "继续下载")

        BaseInstaller.cleanLeftovers(runDir: runDir(root)) // what AppModel does at launch
        let relaunched = launch(root, from: o)
        XCTAssertTrue(relaunched.downloadPaused)
        XCTAssertEqual(screen(relaunched).title, "运行环境下载已暂停")
        XCTAssertEqual(screen(relaunched).autoAction, .none)
        XCTAssertEqual(button(relaunched), "继续下载")
        XCTAssertEqual(button(relaunched, .sheet), "继续下载")
        relaunched.startDownload(resume: true) // 「继续下载」
        XCTAssertFalse(relaunched.downloadPaused)
        XCTAssertFalse(BaseDownloadPause.isMarked(runDir: runDir(root)))
        XCTAssertEqual(workingTitle(relaunched), "正在继续下载…")
        assertResumedToTheEnd(relaunched, o)
    }

    /// A dropped connection is not a pause: the failure callback's real resume point survives a relaunch, which
    /// continues by itself (the page's auto action) with a non-zero Range.
    func testIssue24LostTransferIsNotPausedAndAutoResumesWithRange() throws {
        let root = try preparedRoot()
        let o = try origin(.drop)
        let first = launch(root, from: o)
        first.startDownload(resume: true)
        waitUntil("the transfer is cut off") { if case .failed = first.state { return true }; return false }
        XCTAssertFalse(first.downloadPaused)
        XCTAssertFalse(BaseDownloadPause.isMarked(runDir: runDir(root)))
        XCTAssertNotNil(BaseResume.load(runDir: runDir(root)), "the failure carries URLSession's resume data")

        BaseInstaller.cleanLeftovers(runDir: runDir(root))
        let relaunched = launch(root, from: o)
        XCTAssertFalse(relaunched.downloadPaused)
        XCTAssertEqual(screen(relaunched).autoAction, .downloadBase)
        relaunched.startDownload(resume: true) // what the page's auto action runs
        XCTAssertEqual(workingTitle(relaunched), "正在继续下载…")
        assertResumedToTheEnd(relaunched, o)
    }

    /// Lets the stopped transfer's own (real) resume callback reach the main queue.
    private func letLateCallbacksLand() {
        let settled = expectation(description: "late callbacks delivered")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { settled.fulfill() }
        wait(for: [settled], timeout: 10)
    }

    /// 「重新下载」 right after 「取消」 only drops the resume point: still paused, nothing starts, and the stopped
    /// transfer's resume data, which URLSession hands back afterwards, does not write the point back.
    func testIssue24DiscardedResumePointIsNotWrittenBackByTheRealLateCallback() throws {
        let root = try preparedRoot()
        let o = try origin(.stall)
        let setup = launch(root, from: o)
        let before = partialDownloads()
        setup.startDownload(resume: true)
        waitUntil("bytes arrive") { setup.phase == .downloading }
        setup.cancel()
        setup.discardResume() // before URLSession's resume data can reach the main queue
        letLateCallbacksLand()
        XCTAssertNil(BaseResume.load(runDir: runDir(root)), "late callback of a discarded transfer")
        XCTAssertEqual(partialDownloads().subtracting(before), [], "the refused point's partial file is deleted too")
        XCTAssertTrue(setup.downloadPaused)
        XCTAssertFalse(setup.isWorking)
        XCTAssertEqual(screen(setup).title, "运行环境下载已暂停")
        XCTAssertEqual(button(setup), "重新下载")
        XCTAssertEqual(o.requests.count, 1, "discarding never starts a transfer")
    }

    /// A stopped transfer's late resume data never lands on top of the transfer started after it.
    func testIssue24LateResumeDataOfAnEarlierTransferIsIgnored() throws {
        let root = try preparedRoot()
        let o = try origin(.stall)
        let setup = launch(root, from: o)
        let before = partialDownloads()
        setup.startDownload(resume: true)
        waitUntil("bytes arrive") { setup.phase == .downloading }
        setup.cancel()
        setup.startDownload(resume: false) // started again before the old resume data arrives
        waitUntil("second transfer receives bytes") { setup.phase == .downloading && o.requests.count == 2 }
        letLateCallbacksLand()
        XCTAssertNil(BaseResume.load(runDir: runDir(root)), "the earlier transfer's point is not written back")
        XCTAssertFalse(setup.downloadPaused)
        setup.cancel()
        waitUntil("the current transfer's own point is kept") { setup.resumable != nil }
        XCTAssertEqual(o.requests.map(\.range), [nil, nil])
        let kept = try XCTUnwrap(setup.resumable)
        XCTAssertEqual(partialDownloads().subtracting(before), Set(partialFiles(in: kept.resumeData)),
                       "only the current transfer's partial file is left")
    }

    /// URLSession's partial download files (`CFNetworkDownload_*.tmp` in this process's temporary directory).
    private func partialDownloads() -> Set<URL> {
        let tmp = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? []
        return Set(names.filter { $0.hasPrefix("CFNetworkDownload_") && $0.hasSuffix(".tmp") }
            .map { tmp.appendingPathComponent($0).standardizedFileURL })
    }

    /// The partial file a resume point names, found independently of BaseResume (any nesting, name or path).
    private func partialFiles(in resumeData: Data) -> [URL] {
        func names(_ v: Any) -> [String] {
            if let s = v as? String { return s.contains("CFNetworkDownload_") && s.hasSuffix(".tmp") ? [s] : [] }
            if let a = v as? [Any] { return a.flatMap(names) }
            if let d = v as? [String: Any] { return d.values.flatMap(names) }
            return []
        }
        let plist = (try? PropertyListSerialization.propertyList(from: resumeData, format: nil)) ?? [:]
        let tmp = FileManager.default.temporaryDirectory
        return Array(Set(names(plist).map {
            ($0.hasPrefix("/") ? URL(fileURLWithPath: $0) : tmp.appendingPathComponent($0)).standardizedFileURL
        }))
    }

    /// 「重新下载」 after the resume point arrived drops the downloaded bytes on disk, not just the record (L1).
    func testIssue24DiscardDeletesThePartialDownload() throws {
        let root = try preparedRoot()
        let o = try origin(.stall)
        let setup = launch(root, from: o)
        let before = partialDownloads()
        setup.startDownload(resume: true)
        waitUntil("bytes arrive") { setup.phase == .downloading }
        setup.cancel()
        waitUntil("URLSession hands back resume data") { setup.resumable != nil }
        let files = partialFiles(in: try XCTUnwrap(setup.resumable).resumeData)
        XCTAssertEqual(files.count, 1, "the resume point names its partial file")
        XCTAssertEqual(Set(files), partialDownloads().subtracting(before))
        let size = (try? files.first?.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        XCTAssertGreaterThan(size, 0)
        setup.discardResume()
        XCTAssertEqual(partialDownloads().subtracting(before), [], "downloaded bytes removed from disk")
        XCTAssertNil(BaseResume.load(runDir: runDir(root)))
        XCTAssertTrue(setup.downloadPaused, "discarding keeps the pause")
        XCTAssertEqual(o.requests.count, 1)
    }

    /// The base download follows only https redirects: an http hop is refused before any request is sent to it.
    func testIssue24DownloadRefusesAnHTTPRedirect() throws {
        let root = try preparedRoot()
        let target = try origin(.stall)
        var bytes = [UInt8](repeating: 0, count: 4 << 20)
        for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 2_654_435_761 >> 7) }
        let o = try RangeOrigin(body: Data(bytes), head: 1 << 20, afterHead: .stall, redirect: target.url)
        addTeardownBlock { o.stop() }
        let setup = launch(root, from: o)
        setup.startDownload(resume: true)
        waitUntil("download stops") { !setup.isWorking }
        XCTAssertEqual(o.requests.map(\.path), [RangeOrigin.path])
        XCTAssertEqual(target.requests, [], "the http hop is never followed")
        guard case .failed(let message, _) = setup.state else { return XCTFail("\(setup.state)") }
        XCTAssertTrue(message.contains("HTTPS"), message)
        XCTAssertFalse(setup.downloadPaused)
    }

    /// Quitting right after 「取消」 waits (briefly) for the cancelled transfer's resume point to reach disk, so the
    /// next launch can 「继续下载」; the quit itself still finishes.
    func testIssue24QuitWaitsForTheCancelledTransfersResumePoint() throws {
        let root = try preparedRoot()
        let o = try origin(.stall)
        let app = try AppModel(paths: CCHPaths(root: root))
        defer { app.shutdownControl() }
        let setup = try XCTUnwrap(app.baseSetup)
        setup.allowsLoopbackHTTPForTesting = true
        setup.url = o.url
        setup.sha256 = Self.hex(o.body)
        setup.startDownload(resume: true)
        waitUntil("bytes arrive") { setup.phase == .downloading }
        setup.cancel()
        var savedAtExit: Bool?
        app.stopAll { savedAtExit = BaseResume.load(runDir: self.runDir(root)) != nil } // the process ends here
        waitUntil("quit finishes", timeout: 5) { savedAtExit != nil }
        XCTAssertEqual(savedAtExit, true, "the resume point is on disk when the quit completes")
        let relaunched = launch(root, from: o)
        XCTAssertTrue(relaunched.downloadPaused)
        XCTAssertEqual(button(relaunched), "继续下载")
    }

    /// The pause marker is a write into the data root: it goes through the same layout guard as every other write.
    /// Refused → nothing is written, the refusal is reported, and the screen matches what is on disk.
    func testIssue24PauseMarkerRespectsTheLayoutGuard() throws {
        let root = try preparedRoot()
        let store = AccountStore(paths: CCHPaths(root: root))
        var refusals = 0
        store.onLayoutRefusal = { _ in refusals += 1 }
        let setup = BaseSetup(store: store, onInstalled: { _ in })
        setup.url = pauseURL
        setup.startDownload(resume: true)
        try Data("999\n".utf8).write(to: DataLayout.marker(in: root), options: .atomic) // root replaced underneath
        XCTAssertNotNil(DataLayout.check(root))
        setup.cancel()
        XCTAssertFalse(BaseDownloadPause.isMarked(runDir: runDir(root)), "no write into a refused root")
        XCTAssertEqual(refusals, 1, "the refusal is reported, not swallowed")
        XCTAssertFalse(setup.downloadPaused, "the screen does not claim a pause that was not saved")
        XCTAssertEqual(screen(setup).title, "正在准备 cchouse")
        XCTAssertEqual(setup.state, .idle)
    }

    /// The redirect rule itself: https hops (GitHub → its object storage) pass, anything else is refused.
    func testIssue24RedirectPolicyKeepsHTTPSOnly() {
        XCTAssertTrue(BaseDownload.allowsRedirect(to: URL(string: "https://objects.githubusercontent.com/github-production-release-asset/1/2?sig=x")))
        for bad in ["http://objects.githubusercontent.com/x", "http://127.0.0.1/x", "ftp://example.com/x", "file:///etc/passwd", "https:///x"] {
            XCTAssertFalse(BaseDownload.allowsRedirect(to: URL(string: bad)), bad)
        }
        XCTAssertFalse(BaseDownload.allowsRedirect(to: nil))
    }

    /// Only URLSession's own partial file in this process's temporary directory is ever treated as ours.
    func testIssue24PartialFileIsLimitedToTheSessionTempFile() throws {
        let tmp = FileManager.default.temporaryDirectory
        func data(_ v: Any) throws -> Data { try PropertyListSerialization.data(fromPropertyList: v, format: .binary, options: 0) }
        XCTAssertEqual(BaseResume.partialFile(in: try data(["NSURLSessionResumeInfoTempFileName": "CFNetworkDownload_Ab12.tmp"])),
                       tmp.appendingPathComponent("CFNetworkDownload_Ab12.tmp").standardizedFileURL)
        XCTAssertEqual(BaseResume.partialFile(in: try data(["p": tmp.appendingPathComponent("CFNetworkDownload_Zz9.tmp").path])),
                       tmp.appendingPathComponent("CFNetworkDownload_Zz9.tmp").standardizedFileURL)
        for foreign in ["/Users/x/CFNetworkDownload_Ab12.tmp", "../CFNetworkDownload_Ab12.tmp", "CFNetworkDownload_.tmp",
                        "CFNetworkDownload_a/b.tmp", "notes.tmp", tmp.appendingPathComponent("sub/CFNetworkDownload_Ab12.tmp").path] {
            XCTAssertNil(BaseResume.partialFile(in: try data(["k": foreign])), foreign)
        }
        XCTAssertNil(BaseResume.partialFile(in: Data("not a plist".utf8)))
    }

    /// The quit wait is bounded: with a cancel still pending and no time allowed, the quit goes on at once.
    func testIssue24QuitWaitIsBounded() throws {
        let root = try preparedRoot()
        let o = try origin(.stall)
        let setup = launch(root, from: o)
        setup.startDownload(resume: true)
        waitUntil("bytes arrive") { setup.phase == .downloading }
        setup.cancel()
        let started = Date()
        var done = false
        setup.whenCancelledTransfersSettle(timeout: 0) { done = true }
        waitUntil("bounded quit", timeout: 2) { done }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        var immediate = false
        launch(makeRoot()).whenCancelledTransfersSettle(timeout: 1) { immediate = true }
        XCTAssertTrue(immediate, "nothing pending: no wait at all")
    }

    /// A refused connection (no bytes, no resume point) is not a cancel either.
    func testIssue24NetworkFailureIsNotPaused() throws {
        let root = makeRoot()
        let first = launch(root)
        first.startDownload(resume: true)
        waitUntil("download fails") { if case .failed = first.state { return true }; return false }
        XCTAssertFalse(first.downloadPaused)
        XCTAssertFalse(BaseDownloadPause.isMarked(runDir: runDir(root)))
        XCTAssertEqual(screen(first).title, "正在准备 cchouse")
        XCTAssertEqual(screen(launch(root)).autoAction, .downloadBase)
    }

    /// A stand-in base on a real data root, big enough (sparse 1 GiB disk) that its verify can be caught mid-way.
    private func makeBaseSource(diskBytes: Int) throws -> URL {
        let src = makeRoot().appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let diskURL = src.appendingPathComponent(BaseInstaller.diskName)
        FileManager.default.createFile(atPath: diskURL.path, contents: nil)
        let h = try FileHandle(forWritingTo: diskURL)
        try h.truncate(atOffset: UInt64(diskBytes))
        try h.close()
        var hasher = SHA256()
        let zeros = Data(count: 8 << 20)
        for _ in 0..<(diskBytes / zeros.count) { hasher.update(data: zeros) }
        let efi = Data("efi".utf8)
        try efi.write(to: src.appendingPathComponent(BaseInstaller.efiName))
        let manifest: [String: Any] = [
            "name": "debian13-arm64", "version": "issue52", "capabilities": BaseManifest.required.map(\.rawValue).sorted(),
            "disk": ["sha256": hasher.finalize().map { String(format: "%02x", $0) }.joined(), "size_bytes": diskBytes],
            "efi": ["sha256": Self.hex(efi)],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: src.appendingPathComponent(BaseInstaller.manifestName))
        return src
    }

    /// Cancelling an install rolls it back: .cancelling → .idle, no base, no staging left, and that is not a pause.
    func testIssue52CancelledInstallIsNotPaused() throws {
        let root = try preparedRoot()
        let src = try makeBaseSource(diskBytes: 1 << 30)
        var installed = false
        let setup = launch(root) { _ in installed = true }
        setup.importItem(src)
        var phases: [BaseSetup.Phase] = []
        waitUntil("verifying the copied base", timeout: 60) {
            if phases.last != setup.phase { phases.append(setup.phase) }
            return setup.phase == .verifying || !setup.isWorking
        }
        XCTAssertEqual(setup.phase, .verifying, "the import must still be running to test its cancel: \(phases)")
        setup.cancel()
        XCTAssertEqual(setup.phase, .cancelling)
        XCTAssertFalse(setup.downloadPaused)
        waitUntil("install returns") { !setup.isWorking }
        XCTAssertEqual(setup.state, .idle, "a cancel is not a failure")
        XCTAssertEqual(setup.phase, .idle)
        XCTAssertFalse(installed)
        let paths = CCHPaths(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.baseDir.appendingPathComponent(BaseInstaller.manifestName).path),
                       "nothing committed")
        let left = try FileManager.default.contentsOfDirectory(atPath: paths.runDir.path)
        XCTAssertEqual(left.filter { $0.hasPrefix(BaseInstaller.stagingPrefix) }, [], "staging rolled back")
        XCTAssertFalse(setup.downloadPaused)
        XCTAssertFalse(BaseDownloadPause.isMarked(runDir: runDir(root)), "no pause marker created")
        XCTAssertNotEqual(screen(setup).title, "运行环境下载已暂停")
    }

    /// A finished install (a real folder import of a tiny stand-in base) ends the pause.
    func testIssue24InstallClearsThePause() throws {
        let root = makeRoot()
        try DataLayout.prepare(root)
        let paused = launch(root)
        paused.startDownload(resume: true)
        paused.cancel()
        XCTAssertTrue(paused.downloadPaused)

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
        let importing = launch(root) { installed = $0.version; done.fulfill() }
        XCTAssertTrue(importing.downloadPaused)
        importing.importItem(src)
        wait(for: [done], timeout: 60)
        XCTAssertEqual(installed, "issue24")
        XCTAssertFalse(importing.downloadPaused)
        XCTAssertFalse(BaseDownloadPause.isMarked(runDir: runDir(root)))
    }

    /// The page and the 运行环境 sheet show the same pause; only the page ever starts by itself.
    func testIssue52PausedOnBothSurfaces() throws {
        let setup = launch(try preparedRoot())
        setup.startDownload(resume: false)
        setup.cancel()
        for surface in Surface.allCases {
            XCTAssertEqual(screen(setup, surface).title, "运行环境下载已暂停", surface.rawValue)
            XCTAssertEqual(screen(setup, surface).autoAction, .none, surface.rawValue)
            XCTAssertFalse(screen(setup, surface).newAccountEnabled, surface.rawValue)
            XCTAssertEqual(button(setup, surface), "重新下载", surface.rawValue)
        }
        // Outdated / optional update / Claude Code keep their own titles and buttons.
        var outdated = BaseSetupView.Facts(baseAvailable: true, baseOutdated: true)
        outdated.downloadPaused = true
        XCTAssertEqual(SetupScreenSpec.derive(outdated.snapshot(.page)).title, "需要更新运行环境")
        var update = BaseSetupView.Facts(baseAvailable: true, baseOutdated: false, baseUpdateAvailable: true, claudeInstalled: true)
        update.downloadPaused = true
        let updateSheet = SetupScreenSpec.derive(update.snapshot(.sheet, runtimeRequested: true))
        XCTAssertEqual(updateSheet.title, "更新运行环境")
        XCTAssertEqual(updateSheet.primaryTitle(resumable: false, failed: false), "更新")
    }

    /// 「重新下载」 under 其他来源 only drops the resume point; it never starts a transfer (the pause stays).
    func testSourceLintRedownloadOnlyDiscardsTheResumePoint() throws {
        let src = try source("UI/BaseSetupView.swift")
        XCTAssertTrue(src.contains("Button(\"重新下载\") { setup.discardResume() }"))
        XCTAssertFalse(src.contains("startDownload(resume: false)"))
    }

    func testIssue24PauseIsNotKeptInUserDefaults() throws {
        XCTAssertFalse(try source("BaseSetup.swift").contains("UserDefaults"))
    }

    // MARK: 偏好设置 → 运行环境

    func testSettingsRowShowsTheRunningPhase() {
        XCTAssertEqual(Phase.connecting.statusText, "正在下载")
        XCTAssertEqual(Phase.downloading.statusText, "正在下载")
        XCTAssertEqual(Phase.hashing.statusText, "正在校验")
        XCTAssertEqual(Phase.verifying.statusText, "正在校验")
        XCTAssertEqual(Phase.extracting.statusText, "正在解压")
        XCTAssertEqual(Phase.copying.statusText, "正在复制")
        XCTAssertEqual(Phase.installing.statusText, "正在安装")
        XCTAssertEqual(Phase.cancelling.statusText, "正在取消")
        XCTAssertNil(Phase.idle.statusText)

        // Not installed, downloading: the row says so and offers the progress, not 「准备…」.
        XCTAssertEqual(BaseSetup.settingsSubtitle(phase: .downloading, baseAvailable: false, baseVersion: nil), "正在下载")
        XCTAssertEqual(BaseSetup.settingsSubtitle(phase: .extracting, baseAvailable: false, baseVersion: nil), "正在解压")
        XCTAssertEqual(BaseSetup.settingsSubtitle(phase: .idle, baseAvailable: false, baseVersion: nil), "未安装")
        XCTAssertEqual(BaseSetup.settingsSubtitle(phase: .idle, baseAvailable: true, baseVersion: "0.1.3"), "0.1.3")
        XCTAssertEqual(BaseSetup.settingsSubtitle(phase: .idle, baseAvailable: true, baseVersion: nil), "未知版本")

        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .downloading, baseAvailable: false, baseNeedsSetup: true), "进度")
        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .verifying, baseAvailable: true, baseNeedsSetup: false), "进度")
        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .idle, baseAvailable: false, baseNeedsSetup: true), "安装")
        XCTAssertEqual(BaseSetup.settingsButtonTitle(phase: .idle, baseAvailable: true, baseNeedsSetup: true), "更新")
        XCTAssertNil(BaseSetup.settingsButtonTitle(phase: .idle, baseAvailable: true, baseNeedsSetup: false), "ready: no 重新安装")
    }

    /// The preferences sheet re-renders on the setup's own changes (it used to observe AppModel only).
    func testSourceLintPreferencesObservesBaseSetup() throws {
        let src = try source("UI/NodeSheet.swift")
        XCTAssertTrue(src.contains("@ObservedObject var setup: BaseSetup"))
        XCTAssertTrue(src.contains("BaseSetup.settingsButtonTitle("))
        XCTAssertTrue(src.contains("BaseSetup.settingsSubtitle("))
        let root = try source("UI/RootView.swift")
        XCTAssertTrue(root.contains("PreferencesSheet(setup: model.baseSetup, claudeCache: model.claudeCache)"))
        XCTAssertTrue(src.contains("@ObservedObject var claudeCache: ClaudeCache"))
    }

    /// 偏好设置 → Claude Code: version when downloaded, 「未下载」 when not, live progress while working.
    func testClaudeCodeSettingsSubtitle() {
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.idle, installed: "2.1.334"), "2.1.334")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.idle, installed: nil), "未下载")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.working(title: "正在下载", detail: "12 / 140 MB", fraction: 0.1), installed: nil),
                       "正在下载 · 12 / 140 MB")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.working(title: "正在校验", detail: nil, fraction: nil), installed: "2.1.334"), "正在校验")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.failed("网络不可用", detail: nil), installed: nil), "网络不可用")
    }

    // MARK: progress sheet

    /// One 「取消」 for every phase; the line under the bar is the download's quantity or one short status.
    func testProgressStatusAndCancelMatchThePhase() {
        for p in [Phase.connecting, .downloading, .preparing, .hashing, .extracting, .copying, .verifying, .installing] {
            XCTAssertTrue(p.canCancel, "\(p)")
        }
        XCTAssertFalse(Phase.cancelling.canCancel)
        XCTAssertEqual(SetupScreenSpec.cancelTitle, "取消")
        XCTAssertEqual(BaseSetupView.progressStatus(title: "正在下载运行环境", detail: "312.4 / 820.0 MB · 6.3 MB/s"),
                       "312.4 / 820.0 MB · 6.3 MB/s")
        XCTAssertEqual(BaseSetupView.progressStatus(title: "正在连接…", detail: nil), "正在下载…")
        XCTAssertEqual(BaseSetupView.progressStatus(title: "正在校验下载的文件", detail: "37%"), "正在安装…")
        XCTAssertEqual(BaseSetupView.progressStatus(title: "正在解压并校验 Claude Code", detail: "2.1.334"), "正在安装…")
        XCTAssertEqual(BaseSetupView.progressStatus(title: "正在取消…", detail: nil), "正在取消…")
    }

    /// Close button / Esc dismiss the sheet while work runs; cancel is a separate, Esc-free button.
    func testSourceLintProgressSheetCanBeClosedWhileWorking() throws {
        let src = try source("UI/BaseSetupView.swift")
        XCTAssertFalse(src.contains(".interactiveDismissDisabled(setup.isWorking)"))
        XCTAssertFalse(src.contains(".disabled(setup.isWorking)"))
        XCTAssertTrue(src.contains(".keyboardShortcut(.cancelAction)"))
        XCTAssertEqual(src.components(separatedBy: ".keyboardShortcut(.cancelAction)").count - 1, 1, "only the close button takes Esc")
        XCTAssertTrue(src.contains("SetupScreenSpec.cancelTitle"))
        // No footnotes at all: nothing on the page can say 「关闭此窗口」 (AGENTS.md UI §3).
        for gone in ["关闭此窗口", "断点继续", "不会改动现有数据", "SetupSteps", "intro"] {
            XCTAssertFalse(src.contains(gone), gone)
        }
    }
}

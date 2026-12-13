import CCHCore
import CryptoKit
import XCTest
@testable import CCHouseKit

@MainActor
final class RuntimeSetupTests: XCTestCase {
    func testSetupCommitsVerifiedMediaAndInstallsPinnedClaude() async throws {
        let (store, cache, manifest, media) = try fixture()
        let worker = RuntimeWorker(store: store, media: media)
        let setup = BaseSetup(store: store, claudeCache: cache, inputs: .init(
            manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker
        )) { XCTAssertTrue($0) }
        setup.start()
        XCTAssertTrue(setup.isWorking)
        await setup.waitUntilStopped()
        XCTAssertEqual(setup.state, .idle)
        XCTAssertEqual(store.baseInfo?.diskID, manifest.diskID)
        XCTAssertEqual(cache.installedVersion, manifest.claudeCode.version)
        let events = await worker.events
        XCTAssertEqual(Set(events.prefix(2)), ["system", "claude"])
        XCTAssertEqual(Array(events.dropFirst(2)), ["guest-bin", "provision", "collect"])
        XCTAssertFalse(setup.hasPartial)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.runDir.path)
            .allSatisfy { !$0.hasPrefix(BaseManifest.stagingPrefix) })
    }

    func testCancelDrainsBeforeRetryAndPersistsAcrossRelaunch() async throws {
        let (store, cache, manifest, media) = try fixture()
        let worker = RuntimeWorker(store: store, media: media, suspended: true)
        let inputs = BaseSetup.Inputs(manifest: manifest, indexSize: 1, downloader: worker, provisioner: worker, guestBin: worker)
        let setup = BaseSetup(store: store, claudeCache: cache, inputs: inputs) { XCTAssertFalse($0) }
        setup.start()
        let deadline = ContinuousClock.now + .seconds(2)
        while await worker.events.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let started = await worker.events
        XCTAssertEqual(Set(started), ["system", "claude"])
        setup.cancel()
        setup.start()
        await setup.waitUntilStopped()
        XCTAssertFalse(setup.isWorking)
        XCTAssertNil(store.baseInfo)
        XCTAssertNil(cache.installedVersion)
        XCTAssertEqual(setup.state, .idle)
        let reopened = BaseSetup(store: store, claudeCache: cache, inputs: inputs) { _ in }
        XCTAssertTrue(reopened.downloadPaused)
        let events = await worker.events
        XCTAssertEqual(events.count, 2, "cancelling must drain both tasks before admitting retry")
    }

    private func fixture() throws -> (AccountStore, ClaudeCache, RuntimeManifest, Data) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runtime-setup-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let media = Data("fixture binary".utf8)
        let hash = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
        var data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var claude = try XCTUnwrap(data["claude_code"] as? [String: Any])
        claude["raw_sha256"] = hash
        claude["raw_size_bytes"] = media.count
        data["claude_code"] = claude
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: JSONSerialization.data(withJSONObject: data))
        return (store, ClaudeCache(paths: paths), manifest, media)
    }

    func testPauseAndDiscardKeepVerifiedComponents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runtime-setup-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let marker = paths.runDir.appendingPathComponent("base-paused")
        try FileOps.writeAtomically(Data("paused\n".utf8), to: marker, mode: 0o600)
        for directory in [paths.downloadsPartDir, paths.downloadsSHA256Dir] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let hash = String(repeating: "a", count: 64)
        let partial = paths.downloadsPartDir.appendingPathComponent(hash + ".part")
        let verified = paths.downloadsSHA256Dir.appendingPathComponent(hash)
        let sentinel = paths.downloadsPartDir.appendingPathComponent("sentinel")
        let bytes = Data("fixture".utf8)
        for file in [partial, verified, sentinel] { try bytes.write(to: file) }
        let setup = BaseSetup(store: store, claudeCache: ClaudeCache(paths: paths)) { _ in }
        XCTAssertTrue(setup.downloadPaused)
        XCTAssertTrue(setup.hasPartial)
        setup.discardResume()
        XCTAssertTrue(setup.downloadPaused)
        XCTAssertFalse(setup.hasPartial)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertEqual(try Data(contentsOf: verified), bytes)
        XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
    }

    func testClaudeCodeSettingsSubtitle() {
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.idle, installed: "2.1.334"), "当前版本 2.1.334")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.idle, installed: nil), "未下载")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.working(title: "正在下载", detail: "12 / 140 MB", fraction: 0.1), installed: nil),
                       "正在下载 · 12 / 140 MB")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.working(title: "正在校验", detail: nil, fraction: nil), installed: "2.1.334"), "正在校验")
        XCTAssertEqual(PreferencesSheet.claudeSubtitle(.failed("网络不可用", detail: nil), installed: nil), "网络不可用")
    }
}


private actor RuntimeWorker: ComponentDownloaderProtocol, LocalProvisionerProtocol, GuestBinProviding {
    let store: AccountStore
    let media: Data
    let suspended: Bool
    var events: [String] = []
    private var preparedManifest: RuntimeManifest?

    init(store: AccountStore, media: Data, suspended: Bool = false) {
        self.store = store
        self.media = media
        self.suspended = suspended
    }

    func prepareUpgradePackages(_ upgrade: AccountUpgrade, allowDownload: Bool) async throws -> Bool {
        XCTFail("No account upgrade expected during initial setup")
        return false
    }

    func prepareSystemComponents(_ manifest: RuntimeManifest,
        progress: @escaping @Sendable (ComponentDownloadProgress) -> Void) async throws -> PreparedSystemComponents {
        events.append("system")
        preparedManifest = manifest
        if suspended {
            do { try await Task.sleep(for: .seconds(30)) }
            catch {
                progress(.init(stage: .verifying, totalBytes: 10, completedBytes: 10, bytesPerSecond: 0,
                               isSwitchingSource: false, isResumeProgressConfirmed: true))
                throw error
            }
        }
        // Meet the other downloader so this test fails if the two become serial again.
        let deadline = ContinuousClock.now + .seconds(2)
        while !events.contains("claude") && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard events.contains("claude") else { throw RuntimeError("Claude download did not start in parallel") }
        return .init(debianImage: store.paths.root, packagesIndex: store.paths.root, debPackages: [:])
    }

    func prepareClaudeCode(_ manifest: RuntimeManifest,
        progress: @escaping @Sendable (ComponentDownloadProgress) -> Void) async throws -> PreparedClaudeComponent {
        events.append("claude")
        if suspended { try await Task.sleep(for: .seconds(30)) }
        let file = store.paths.root.appendingPathComponent("pinned-claude")
        try FileOps.writeAtomically(media, to: file, mode: 0o600)
        return .raw(file)
    }

    func prepareGuestBin() async throws -> URL {
        events.append("guest-bin")
        return store.paths.guestBinDir
    }

    func provision(_ components: PreparedSystemComponents, stagingDir: URL, guestBinDir: URL,
        progress: @escaping @Sendable (ProvisioningProgress) -> Void) async throws -> ProvisioningResult {
        events.append("provision")
        XCTAssertEqual(guestBinDir, store.paths.guestBinDir)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let hash = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        let manifest = try XCTUnwrap(preparedManifest)
        for name in [BaseManifest.diskName, BaseManifest.efiName] {
            try media.write(to: stagingDir.appendingPathComponent(name))
        }
        try BaseManifest(version: manifest.manifestVersion, diskID: manifest.diskID, diskSHA256: hash,
                         diskSize: UInt64(media.count), efiSHA256: hash).encoded()
            .write(to: stagingDir.appendingPathComponent(BaseManifest.manifestName))
        return .init(sawCompletionMarker: true, scriptExitCode: 0, didShutDownCleanly: true)
    }

    func garbageCollect(retaining manifest: RuntimeManifest) async throws {
        XCTAssertEqual(store.baseInfo?.diskID, manifest.diskID)
        events.append("collect")
    }
}

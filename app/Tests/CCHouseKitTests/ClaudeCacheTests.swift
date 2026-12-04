import AppKit
import CCHCore
import Combine
import CryptoKit
import Darwin
import Virtualization
import XCTest
import libzstd
import os
@testable import CCHouseKit

final class ClaudeCacheTests: XCTestCase {
    @MainActor
    func testPinnedZstdAndRawInstallVerifyTheLockedBinary() async throws {
        let paths = paths()
        try DataLayout.prepare(paths.root)
        let raw = Data("locked Claude Code fixture".utf8)
        let compressed = zstd(raw)
        let pin = try pinned(version, raw: raw, compressed: compressed)
        let zstFile = paths.root.appendingPathComponent("payload.zst")
        let rawFile = paths.root.appendingPathComponent("payload.raw")
        try compressed.write(to: zstFile)
        try raw.write(to: rawFile)

        let cache = makeCache(paths)
        try await cache.installPinned(.zst(zstFile), manifest: pin)
        XCTAssertEqual(cache.installedVersion, version)
        XCTAssertEqual(try Data(contentsOf: binary(version, in: paths)), raw)

        // A valid raw fallback repairs the same version if its installed binary was damaged.
        try Data(repeating: 0, count: raw.count).write(to: binary(version, in: paths))
        try await cache.installPinned(.raw(rawFile), manifest: pin)
        XCTAssertEqual(try Data(contentsOf: binary(version, in: paths)), raw)
        let before = try fm.attributesOfItem(atPath: binary(version, in: paths).path)[.systemFileNumber] as? NSNumber
        try await cache.installPinned(.raw(rawFile), manifest: pin)
        let after = try fm.attributesOfItem(atPath: binary(version, in: paths).path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(before, after)
        try assertNoStaging(in: paths)
    }

    @MainActor
    func testPinnedInstallRejectsTamperedArtifacts() async throws {
        let paths = paths()
        try DataLayout.prepare(paths.root)
        let body = Data("correct pinned fixture".utf8)
        let compressed = zstd(body)
        let pin = try pinned(version, raw: body, compressed: compressed)
        let file = paths.root.appendingPathComponent("payload")
        let cache = makeCache(paths)
        let wrongRaw = Data(repeating: 0, count: body.count)
        let wrongPin = try pinned(version, raw: wrongRaw, compressed: compressed)
        for (artifact, input, manifest) in [
            (PreparedClaudeComponent.raw(file), wrongRaw, pin),
            (.raw(file), Data(body.dropLast()), pin),
            (.zst(file), compressed, wrongPin),
            (.zst(file), Data(compressed.dropLast()), pin),
        ] {
            try input.write(to: file)
            do {
                try await cache.installPinned(artifact, manifest: manifest)
                XCTFail("Unverified artifact was installed")
            } catch {
                XCTAssertNil(cache.installedVersion)
                XCTAssertFalse(fm.fileExists(atPath: binary(version, in: paths).path))
            }
        }
        try Data(repeating: 0, count: compressed.count).write(to: file)
        do {
            try await cache.installPinned(.zst(file), manifest: pin)
            XCTFail("Unverified compressed bytes reached the installer")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("SHA-256"))
            XCTAssertNil(cache.installedVersion)
        }
        try assertNoStaging(in: paths)
    }

    @MainActor
    func testPinnedInstallKeepsNumericallyNewerManualUpdate() async throws {
        let paths = paths()
        let newer = "2.10.1"
        let manualBody = Data("newer manual update".utf8)
        serve([
            "/latest": Reply(body: Data(newer.utf8)),
            "/\(newer)/manifest.json": try manifest(newer, data: manualBody),
            "/\(newer)/linux-arm64/claude": Reply(body: manualBody),
        ])
        let cache = makeCache(paths)
        let installed = await ensure(cache)
        XCTAssertTrue(installed)
        XCTAssertEqual(cache.installedVersion, newer)
        let raw = Data("older pinned update".utf8)
        let file = paths.root.appendingPathComponent("payload.raw")
        try raw.write(to: file)
        try await cache.installPinned(.raw(file), manifest: pinned("2.9.9999", raw: raw, compressed: zstd(raw)))
        XCTAssertEqual(cache.installedVersion, newer)
        XCTAssertEqual(try Data(contentsOf: binary(newer, in: paths)), manualBody)
        XCTAssertFalse(fm.fileExists(atPath: binary("2.9.9999", in: paths).path))
        try assertNoStaging(in: paths)
    }

    private func pinned(_ version: String, raw: Data, compressed: Data) throws -> ClaudeCodePinned {
        func hash(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        return try JSONDecoder().decode(ClaudeCodePinned.self, from: JSONSerialization.data(withJSONObject: [
            "version": version, "allowed_hosts": ["downloads.claude.ai"],
            "zst_url": "https://downloads.claude.ai/claude.zst", "zst_size_bytes": compressed.count,
            "zst_sha256": hash(compressed),
            "raw_url": "https://downloads.claude.ai/claude", "raw_size_bytes": raw.count, "raw_sha256": hash(raw),
        ]))
    }

    private struct Reply {
        var status = 200
        var body = Data()
        var onRequest: (() -> Void)?
        var hold = false
    }

    private final class ReleaseProtocol: URLProtocol, @unchecked Sendable {
        struct Server {
            var routes: [String: Reply] = [:]
            var requests: [String] = []
        }

        static let server = OSAllocatedUnfairLock(initialState: Server())

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url, url.scheme == "https", url.host == "downloads.claude.ai",
                  url.path.hasPrefix("/claude-code-releases/") else {
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            let path = String(url.path.dropFirst("/claude-code-releases".count))
            let reply = Self.server.withLock { server in
                server.requests.append(path)
                return server.routes[path] ?? Reply(status: 404)
            }
            let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                           headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for offset in stride(from: 0, to: reply.body.count, by: 32 << 10) {
                let end = min(offset + (32 << 10), reply.body.count)
                client?.urlProtocol(self, didLoad: reply.body.subdata(in: offset..<end))
            }
            reply.onRequest?()
            if !reply.hold { client?.urlProtocolDidFinishLoading(self) }
        }

        override func stopLoading() {}
    }

    private let fm = FileManager.default
    private let version = "2.1.334"
    private let startupID = AccountID("startup-fixture")!

    private func paths() -> CCHPaths {
        let root = fm.temporaryDirectory.appendingPathComponent("cch-claude-test-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return CCHPaths(root: root)
    }

    @MainActor private func makeCache(_ paths: CCHPaths) -> ClaudeCache {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReleaseProtocol.self]
        return ClaudeCache(paths: paths, configuration: config)
    }

    private func serve(_ routes: [String: Reply]) {
        ReleaseProtocol.server.withLock { $0 = .init(routes: routes) }
    }

    private var requests: [String] { ReleaseProtocol.server.withLock { $0.requests } }

    private func manifest(_ version: String, data: Data, checksum: String? = nil, size: Int? = nil,
                          platform: String = "linux-arm64") throws -> Reply {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return Reply(body: try JSONSerialization.data(withJSONObject: [
            "version": version,
            "platforms": [platform: ["checksum": checksum ?? hash, "size": size ?? data.count]],
        ]))
    }

    private func zstd(_ data: Data) -> Data {
        var buffer = Data(count: ZSTD_compressBound(data.count))
        let count = buffer.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { input in
                ZSTD_compress(output.baseAddress, output.count, input.baseAddress, input.count, 3)
            }
        }
        precondition(ZSTD_isError(count) == 0)
        return buffer.prefix(count)
    }

    @MainActor private func ensure(_ cache: ClaudeCache, forceCheck: Bool = true) async -> Bool {
        await withCheckedContinuation { result in
            cache.ensureLatest(forceCheck: forceCheck) { result.resume(returning: $0) }
        }
    }

    private func binary(_ version: String, in paths: CCHPaths) -> URL {
        paths.claudeVersionsDir.appendingPathComponent(version).appendingPathComponent("claude")
    }

    private func assertNoStaging(in paths: CCHPaths, file: StaticString = #filePath, line: UInt = #line) throws {
        let names = try fm.contentsOfDirectory(atPath: paths.claudeCacheDir.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".install-") || $0.hasSuffix(".tmp") }, file: file, line: line)
    }

    private func launchPaths() -> CCHPaths {
        // Keep run/control.sock within sockaddr_un's path limit.
        let paths = CCHPaths(root: URL(fileURLWithPath: "/tmp/cch42-\(UUID().uuidString.prefix(8))"))
        addTeardownBlock { try FileManager.default.removeItem(at: paths.root) }
        return paths
    }

    @MainActor private func makeStartupModel(_ paths: CCHPaths) throws -> AppModel {
        _ = NSApplication.shared
        let model = try AppModel(paths: paths, secrets: MemorySecretStore(), makeClaudeCache: makeCache)
        addTeardownBlock { @MainActor in model.shutdownControl() }
        return model
    }

    @MainActor private func launchModel(_ paths: CCHPaths) throws -> AppModel {
        let model = try makeStartupModel(paths)
        model.prepareClaudeCacheOnFirstWindow()
        return model
    }

    @discardableResult
    private func seedLaunch(_ paths: CCHPaths, hasAccount: Bool = true,
                            capabilities: Set<GuestCapability>? = BaseManifest.required) throws -> AccountStore {
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        if hasAccount {
            try store.save(AccountConfig(id: startupID, displayName: "示例账号", macAddress: "02:00:00:00:00:01",
                                         cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA"))
        }
        if let capabilities {
            try Data().write(to: paths.baseDisk)
            try Data().write(to: paths.baseEFI)
            let manifest = ["version": "2026.12.1", "capabilities": capabilities.map(\.rawValue).sorted()] as [String: Any]
            try JSONSerialization.data(withJSONObject: manifest).write(to: paths.baseManifest)
        }
        return store
    }

    private func seedUnreadableAccount(_ paths: CCHPaths) throws {
        let id = AccountID("broken-fixture")!
        try fm.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: false)
        try Data("invalid config".utf8).write(to: paths.configFile(id))
    }

    @MainActor private func waitForCache(_ model: AppModel, timeout: TimeInterval = 5,
                                         matching predicate: @escaping (ClaudeCache.State) -> Bool) async {
        let reached = expectation(description: "Claude cache reached expected state")
        let subscription = model.claudeCache.$state.first(where: predicate).sink { _ in reached.fulfill() }
        defer { subscription.cancel() }
        await fulfillment(of: [reached], timeout: timeout)
    }

    @MainActor private func waitForFailure(_ model: AppModel) async {
        await waitForCache(model) { if case .failed = $0 { return true }; return false }
    }

    @MainActor func testLaunchPreparesMissingClaudeCacheForExistingAccount() async throws {
        serve(["/latest": Reply(status: 503)])
        let paths = launchPaths()
        try seedLaunch(paths)

        let model = try makeStartupModel(paths)
        XCTAssertEqual(model.selected?.id, startupID)
        XCTAssertTrue(model.baseAvailable)
        XCTAssertFalse(model.baseOutdated)
        XCTAssertTrue(model.claudeNeedsSetup)
        XCTAssertNil(model.claudeCache.installedVersion)
        XCTAssertNil(model.sheet)
        XCTAssertFalse(model.claudeCache.isWorking)
        XCTAssertEqual(requests, [])

        model.prepareClaudeCacheOnFirstWindow()
        XCTAssertEqual(model.sheet?.id, AppModel.Sheet.claudeSetup.id)
        XCTAssertTrue(model.claudeCache.isWorking)
        guard model.claudeCache.isWorking else { return }
        await waitForFailure(model)
        XCTAssertEqual(model.sheet?.id, AppModel.Sheet.claudeSetup.id)
        guard case .failed(_, let detail) = model.claudeCache.state else { return XCTFail("Expected failed download") }
        XCTAssertTrue(detail?.contains("HTTP 503") == true)
        XCTAssertEqual(requests, ["/latest"])

        model.sheet = nil
        model.prepareClaudeCacheOnFirstWindow()
        model.sheet = .preferences
        model.sheet = nil
        model.prepareClaudeCacheOnFirstWindow()
        XCTAssertNil(model.sheet)
        XCTAssertFalse(model.claudeCache.isWorking)
        XCTAssertEqual(requests, ["/latest"])
    }

    @MainActor func testLaunchKeepsThePageRouteAndRequiresAUsableBaseAndEmptyCache() throws {
        serve([:])
        let noAccount = launchPaths()
        try seedLaunch(noAccount, hasAccount: false)
        let onboarding = try launchModel(noAccount)
        XCTAssertNil(onboarding.selected)
        XCTAssertNil(onboarding.sheet)
        XCTAssertFalse(onboarding.claudeCache.isWorking)
        XCTAssertEqual(SetupScreenSpec.derive(BaseSetupView.liveFacts(onboarding).snapshot(.page)).autoAction, .downloadClaude)

        for capabilities in [nil, BaseManifest.required.subtracting([.claudeCache])] {
            let paths = launchPaths()
            try seedLaunch(paths, capabilities: capabilities)
            let model = try launchModel(paths)
            XCTAssertEqual(model.baseOutdated, capabilities != nil)
            XCTAssertTrue(model.baseNeedsSetup)
            XCTAssertNil(model.sheet)
            model.downloadClaudeCode()
            XCTAssertFalse(model.claudeCache.isWorking)
        }

        let installed = launchPaths()
        try seedLaunch(installed)
        try ClaudeCacheStorage.prepareVersions(in: installed)
        let cachedBinary = binary(version, in: installed)
        try fm.createDirectory(at: cachedBinary.deletingLastPathComponent(), withIntermediateDirectories: false)
        try Data("synthetic cache".utf8).write(to: cachedBinary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cachedBinary.path)
        try Data(version.utf8).write(to: installed.claudeCurrentFile)
        let model = try launchModel(installed)
        XCTAssertEqual(model.claudeCache.installedVersion, version)
        XCTAssertNil(model.sheet)
        XCTAssertFalse(model.claudeCache.isWorking)
        XCTAssertEqual(requests, [])
    }

    @MainActor func testLaunchWaitsForRecoveryAndAnOpenSheet() async throws {
        serve(["/latest": Reply(status: 503)])
        let paths = launchPaths()
        try seedLaunch(paths)
        try seedUnreadableAccount(paths)
        let model = try launchModel(paths)
        XCTAssertEqual(model.selected?.id, startupID)
        guard case .recoveryError? = model.dialog else { return XCTFail("Expected the recovery dialog") }
        XCTAssertNil(model.sheet)
        XCTAssertFalse(model.claudeCache.isWorking)

        model.sheet = .preferences
        model.dialog = nil
        // Give the dismissal callback a turn while preferences still own the sheet.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(model.sheet?.id, AppModel.Sheet.preferences.id)
        XCTAssertEqual(requests, [])

        model.sheet = nil
        await waitForFailure(model)
        XCTAssertEqual(model.sheet?.id, AppModel.Sheet.claudeSetup.id)
        XCTAssertEqual(requests, ["/latest"])
    }

    @MainActor func testLaunchLetsTheAutomaticRecoveryToastFinishBeforeSetup() async throws {
        serve(["/latest": Reply(status: 503)])
        let paths = launchPaths()
        let store = try seedLaunch(paths)
        // A killed upgrade before publishing its phase can be rolled back from the original files.
        let journal = store.upgradeOld(startupID)
        try Data("original vm disk".utf8).write(to: paths.disk(startupID))
        try Data("original vm efi".utf8).write(to: paths.efi(startupID))
        try fm.createDirectory(at: journal, withIntermediateDirectories: false)
        try fm.copyItem(at: paths.configFile(startupID), to: journal.appendingPathComponent("config.json"))
        try Data().write(to: journal.appendingPathComponent("retains-backups"))

        let model = try launchModel(paths)
        XCTAssertNil(model.dialog)
        XCTAssertNil(model.sheet)
        let recovery = expectation(description: "successful recovery remains visible as a toast")
        let subscription = model.$toast.compactMap { $0 }.first().sink { toast in
            XCTAssertTrue(toast.message.contains("已自动恢复到升级前"))
            recovery.fulfill()
        }
        defer { subscription.cancel() }
        await fulfillment(of: [recovery], timeout: 5)
        XCTAssertNil(model.sheet)
        XCTAssertFalse(model.claudeCache.isWorking)
        XCTAssertEqual(requests, [])

        await waitForCache(model, timeout: 10) { if case .failed = $0 { return true }; return false }
        XCTAssertEqual(model.sheet?.id, AppModel.Sheet.claudeSetup.id)
        XCTAssertEqual(requests, ["/latest"])
    }

    @MainActor func testLaunchKeepsCancellationAndLaterAndAllowsManualRetry() async throws {
        let requested = expectation(description: "automatic request reached the substitute")
        serve(["/latest": Reply(onRequest: { requested.fulfill() }, hold: true)])
        let paths = launchPaths()
        try seedLaunch(paths)
        let model = try launchModel(paths)
        model.downloadClaudeCode()
        await fulfillment(of: [requested], timeout: 5)
        model.cancelClaudeCode()
        await waitForCache(model) { $0 == .idle }
        XCTAssertEqual(requests, ["/latest"])
        XCTAssertEqual(model.sheet?.id, AppModel.Sheet.claudeSetup.id)

        model.deferClaudeCode()
        model.prepareClaudeCacheOnFirstWindow()
        XCTAssertTrue(model.claudeSetupDeferred)
        XCTAssertNil(model.sheet)
        XCTAssertFalse(model.claudeCache.isWorking)
        XCTAssertFalse(fm.fileExists(atPath: paths.claudeCurrentFile.path))

        let raw = Data("release bytes".utf8)
        serve([
            "/latest": Reply(body: Data(version.utf8)),
            "/\(version)/manifest.json": try manifest(version, data: raw),
            "/\(version)/linux-arm64/claude": Reply(body: raw),
        ])
        model.sheet = .preferences
        model.sheet = nil
        XCTAssertFalse(model.claudeCache.isWorking)
        model.downloadClaudeCode()
        await waitForCache(model) { $0 == .idle }
        XCTAssertFalse(model.claudeSetupDeferred)
        XCTAssertEqual(model.claudeCache.installedVersion, version)
        XCTAssertEqual(try Data(contentsOf: binary(version, in: paths)), raw)
        XCTAssertEqual(requests, ["/latest", "/\(version)/manifest.json", "/\(version)/manifest.zst.json",
                                  "/\(version)/linux-arm64/claude"])
    }

    @MainActor func testLaunchDoesNotStartPendingSetupDuringQuit() async throws {
        serve([:])
        let paths = launchPaths()
        try seedLaunch(paths)
        try seedUnreadableAccount(paths)
        let model = try launchModel(paths)
        guard case .recoveryError? = model.dialog else { return XCTFail("Expected the recovery dialog") }
        let stopped = expectation(description: "normal shutdown reached completion")
        model.stopAll { stopped.fulfill() }
        model.dialog = nil
        await fulfillment(of: [stopped], timeout: 5)
        XCTAssertTrue(model.isQuitting)
        XCTAssertNil(model.sheet)
        XCTAssertFalse(model.claudeCache.isWorking)
        XCTAssertEqual(requests, [])
    }

    @MainActor func testZstdInstallStreamsAndVerifiesBothRepresentations() async throws {
        let paths = paths()
        let cache = makeCache(paths)
        var seed: UInt64 = 1
        let raw = Data((0..<(1_350 << 10)).map { _ in
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return UInt8(truncatingIfNeeded: seed >> 56)
        })
        let compressed = zstd(raw)
        XCTAssertGreaterThan(compressed.count, 1 << 20)
        serve([
            "/latest": Reply(body: Data((version + "\n").utf8)),
            "/\(version)/manifest.json": try manifest(version, data: raw),
            "/\(version)/manifest.zst.json": try manifest(version, data: compressed),
            "/\(version)/linux-arm64/claude.zst": Reply(body: compressed),
        ])
        var states: [ClaudeCache.State] = []
        let subscription = cache.$state.sink { states.append($0) }
        defer { subscription.cancel() }

        let installed = await ensure(cache)
        XCTAssertTrue(installed, "\(cache.state)")
        XCTAssertEqual(cache.installedVersion, version)
        XCTAssertEqual(try Data(contentsOf: binary(version, in: paths)), raw)
        XCTAssertEqual(try fm.attributesOfItem(atPath: binary(version, in: paths).path)[.posixPermissions] as? Int, 0o755)
        XCTAssertTrue(states.contains { if case .working(_, _, 1?) = $0 { return true }; return false })
        let downloadDetails = states.compactMap { state -> String? in
            guard case .working("正在下载 Claude Code", let detail, _) = state else { return nil }
            return detail
        }
        XCTAssertFalse(downloadDetails.isEmpty)
        XCTAssertTrue(downloadDetails.allSatisfy { $0.contains(" / 1 MB · ") && $0.hasSuffix(" MB/s") },
                      "\(downloadDetails)")
        XCTAssertEqual(requests, ["/latest", "/\(version)/manifest.json", "/\(version)/manifest.zst.json",
                                  "/\(version)/linux-arm64/claude.zst"])
        try assertNoStaging(in: paths)

        serve(["/latest": Reply(body: Data(version.utf8))])
        let alreadyCurrent = await ensure(cache)
        XCTAssertTrue(alreadyCurrent)
        XCTAssertEqual(requests, ["/latest"])

        serve([:])
        let locallyAvailable = await ensure(cache, forceCheck: false)
        XCTAssertTrue(locallyAvailable)
        XCTAssertEqual(requests, [])
    }

    @MainActor func testMalformedMetadataAndPathTraversalAreRejected() async throws {
        let paths = paths()
        let cache = makeCache(paths)
        let raw = Data("release".utf8)
        let payloads = [
            try manifest(version, data: raw, checksum: String(repeating: "g", count: 64)),
            try manifest(version, data: raw, size: 0),
            try manifest(version, data: raw, platform: "linux-x64"),
            try manifest("1.2.3", data: raw),
        ]
        for reply in payloads {
            serve(["/latest": Reply(body: Data(version.utf8)), "/\(version)/manifest.json": reply])
            let installed = await ensure(cache)
            XCTAssertFalse(installed)
            XCTAssertEqual(requests, ["/latest", "/\(version)/manifest.json"])
            guard case .failed = cache.state else { return XCTFail("Expected a manifest error") }
            cache.clearError()
            XCTAssertEqual(cache.state, .idle)
        }
        serve(["/latest": Reply(body: Data("2.1.334-../../outside".utf8))])
        let installed = await ensure(cache)
        XCTAssertFalse(installed)
        XCTAssertEqual(requests, ["/latest"])
        XCTAssertNil(cache.installedVersion)
        try assertNoStaging(in: paths)
    }

    @MainActor func testBadCompressedOrRawChecksRejectWithoutPublishingOrFallback() async throws {
        let paths = paths()
        let cache = makeCache(paths)
        let raw = Data(repeating: 0xab, count: 700 << 10)
        let compressed = zstd(raw)
        let badHash = String(repeating: "1", count: 64)
        let goodRaw = try manifest(version, data: raw)
        let goodCompressed = try manifest(version, data: compressed)
        let truncated = Data(compressed.dropLast())
        let cases = [
            (goodRaw, try manifest(version, data: compressed, checksum: badHash), compressed, "SHA-256"),
            (try manifest(version, data: raw, checksum: badHash), goodCompressed, compressed, "SHA-256"),
            (try manifest(version, data: raw, size: raw.count - 1), goodCompressed, compressed, "文件大小"),
            (try manifest(version, data: raw, size: raw.count + 1), goodCompressed, compressed, "文件大小"),
            (goodRaw, try manifest(version, data: truncated), truncated, "不完整"),
        ]
        for (rawManifest, compressedManifest, payload, expectedError) in cases {
            serve([
                "/latest": Reply(body: Data(version.utf8)),
                "/\(version)/manifest.json": rawManifest,
                "/\(version)/manifest.zst.json": compressedManifest,
                "/\(version)/linux-arm64/claude.zst": Reply(body: payload),
            ])
            let installed = await ensure(cache)
            XCTAssertFalse(installed)
            guard case .failed(_, let detail) = cache.state else { return XCTFail("Expected an integrity error") }
            XCTAssertTrue(detail?.contains(expectedError) == true, "\(cache.state)")
            XCTAssertFalse(requests.contains("/\(version)/linux-arm64/claude"))
            XCTAssertFalse(fm.fileExists(atPath: paths.claudeCurrentFile.path))
            XCTAssertFalse(fm.fileExists(atPath: binary(version, in: paths).path))
            try assertNoStaging(in: paths)
        }
    }

    @MainActor func testRawFallbackSwitchesCurrentAndKeepsPreviousVersion() async throws {
        let paths = paths()
        let cache = makeCache(paths)
        for tag in ["2.1.332", "2.1.333", version] {
            let raw = Data("release \(tag)".utf8)
            var routes = [
                "/latest": Reply(body: Data(tag.utf8)),
                "/\(tag)/manifest.json": try manifest(tag, data: raw),
                "/\(tag)/linux-arm64/claude": Reply(body: raw),
            ]
            if tag == version {
                routes["/\(tag)/manifest.zst.json"] = try manifest(tag, data: zstd(raw))
            }
            serve(routes)
            let installed = await ensure(cache)
            XCTAssertTrue(installed, "\(cache.state)")
            XCTAssertEqual(cache.installedVersion, tag)
            XCTAssertEqual(try String(contentsOf: paths.claudeCurrentFile, encoding: .utf8), tag + "\n")
            XCTAssertEqual(try Data(contentsOf: binary(tag, in: paths)), raw)
            XCTAssertEqual(requests.last, "/\(tag)/linux-arm64/claude")
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: paths.claudeVersionsDir.path).sorted(), ["2.1.333", version])

        let badVersion = "2.1.335"
        let raw = Data("future release".utf8)
        serve([
            "/latest": Reply(body: Data(badVersion.utf8)),
            "/\(badVersion)/manifest.json": try manifest(badVersion, data: raw),
            "/\(badVersion)/linux-arm64/claude": Reply(body: Data(repeating: 1, count: raw.count)),
        ])
        let installed = await ensure(cache)
        XCTAssertFalse(installed)
        XCTAssertEqual(cache.installedVersion, version)
        XCTAssertEqual(try String(contentsOf: paths.claudeCurrentFile, encoding: .utf8), version + "\n")
        XCTAssertFalse(fm.fileExists(atPath: binary(badVersion, in: paths).path))
        try assertNoStaging(in: paths)
    }

    @MainActor func testCancelDiscardsPartialDownload() async throws {
        let paths = paths()
        let cache = makeCache(paths)
        let requested = expectation(description: "partial payload sent")
        let finished = expectation(description: "cancelled operation finished")
        let raw = Data(repeating: 42, count: 2 << 20)
        serve([
            "/latest": Reply(body: Data(version.utf8)),
            "/\(version)/manifest.json": try manifest(version, data: raw),
            "/\(version)/linux-arm64/claude": Reply(body: raw.prefix(32 << 10), onRequest: { requested.fulfill() }, hold: true),
        ])
        cache.ensureLatest { ok in
            XCTAssertFalse(ok)
            finished.fulfill()
        }
        await fulfillment(of: [requested], timeout: 5)
        cache.cancel()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(cache.state, .idle)
        XCTAssertNil(cache.installedVersion)
        XCTAssertFalse(fm.fileExists(atPath: paths.claudeCurrentFile.path))
        try assertNoStaging(in: paths)
    }

    @MainActor func testSameVersionWithCorruptedBytesIsReplaced() async throws {
        let paths = paths()
        let cache = makeCache(paths)
        let raw = Data("release bytes".utf8)
        let routes = [
            "/latest": Reply(body: Data(version.utf8)),
            "/\(version)/manifest.json": try manifest(version, data: raw),
            "/\(version)/linux-arm64/claude": Reply(body: raw),
        ]
        serve(routes)
        let first = await ensure(cache)
        XCTAssertTrue(first)
        let destination = binary(version, in: paths)
        try Data(repeating: 0xff, count: raw.count).write(to: destination)
        serve(routes)
        let repaired = await ensure(cache)
        XCTAssertTrue(repaired)
        XCTAssertEqual(requests.last, "/\(version)/linux-arm64/claude")
        XCTAssertEqual(try Data(contentsOf: destination), raw)
        try assertNoStaging(in: paths)
    }

    @MainActor func testFailedMarkerWriteRollsBackThePublishedVersion() async throws {
        let paths = paths()
        try ClaudeCacheStorage.prepareVersions(in: paths)
        try fm.createDirectory(at: paths.claudeCurrentFile, withIntermediateDirectories: false)
        let cache = makeCache(paths)
        let raw = Data("release bytes".utf8)
        serve([
            "/latest": Reply(body: Data(version.utf8)),
            "/\(version)/manifest.json": try manifest(version, data: raw),
            "/\(version)/linux-arm64/claude": Reply(body: raw),
        ])
        let installed = await ensure(cache)
        XCTAssertFalse(installed)
        XCTAssertNil(cache.installedVersion)
        XCTAssertFalse(fm.fileExists(atPath: binary(version, in: paths).path))
        try assertNoStaging(in: paths)
    }

    func testCacheShareRefusesAnUnmarkedRootAndASymlink() throws {
        let paths = paths()
        let other = self.paths()
        try fm.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try fm.createDirectory(at: other.root, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: paths.claudeCacheDir, withDestinationURL: other.root)
        XCTAssertThrowsError(try ClaudeCacheStorage.prepareShare(in: paths)) {
            XCTAssertTrue($0 is DataLayout.Refusal)
        }
        XCTAssertFalse(fm.fileExists(atPath: DataLayout.marker(in: paths.root).path))
        try fm.removeItem(at: paths.claudeCacheDir)
        try DataLayout.prepare(paths.root)
        try fm.createSymbolicLink(at: paths.claudeCacheDir, withDestinationURL: other.root)
        XCTAssertThrowsError(try ClaudeCacheStorage.prepareShare(in: paths))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: other.root.path), [])
    }

    @MainActor func testVMFactorySharesTheCacheReadOnlyInEveryNetworkMode() async throws {
        let paths = paths()
        try DataLayout.prepare(paths.root)
        let id = AccountID("test-vm")!
        try fm.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        try Data(count: 4096).write(to: paths.disk(id))
        _ = try VZEFIVariableStore(creatingVariableStoreAt: paths.efi(id))
        var sockets: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_DGRAM, 0, &sockets), 0)
        defer { for socket in sockets { close(socket) } }

        for mode in NetworkMode.allCases {
            let config = AccountConfig(id: id, displayName: "fixture", macAddress: "02:00:00:00:00:01",
                                       cpus: 2, memoryMiB: 2048, network: mode, proxy: nil, machineIdB64: "")
            let vm = try VMFactory.buildConfiguration(.init(config: config, paths: paths, network: mode,
                                                            gatewayFD: mode == .hostDirect ? nil : sockets[1],
                                                            displayPixels: CGSize(width: 1280, height: 800),
                                                            consoleLog: paths.root.appendingPathComponent("console.log")))
            try VMFactory.assertIsolation(vm.config, mode: mode)
            let devices = vm.config.directorySharingDevices.compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }
            let caches = devices.filter { $0.tag == "cchclaude" }
            XCTAssertEqual(caches.count, 1)
            let share = try XCTUnwrap(caches.first?.share as? VZSingleDirectoryShare)
            XCTAssertTrue(share.directory.isReadOnly)
            XCTAssertEqual(share.directory.url, paths.claudeCacheDir)
            XCTAssertEqual(try fm.attributesOfItem(atPath: paths.claudeCacheDir.path)[.posixPermissions] as? Int, 0o755)
        }
    }
}

// MARK: First-window routing and UX evidence through the real AppDelegate UI phase

extension ClaudeCacheTests {
    private struct StartupRouteRow: Encodable {
        let id: String
        let entry: String
        let windowVisible: Bool
        let sheet: String
        let latestRequests: Int
        let deferred: Bool
    }

    private static let uxDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../docs/ux").standardizedFileURL

    @MainActor private func withBackgroundWindow(
        _ paths: CCHPaths, run: (AppDelegate, AppModel, NSWindow) async throws -> Void
    ) async throws {
        let app = NSApplication.shared
        let oldActivation = app.activationPolicy()
        let oldMenu = app.mainMenu
        let oldWindowsMenu = app.windowsMenu
        let oldDelegate = AppDelegate.shared
        let oldModel = AppModel.shared
        app.setActivationPolicy(.prohibited)
        defer {
            app.mainMenu = oldMenu
            app.windowsMenu = oldWindowsMenu
            app.setActivationPolicy(oldActivation)
            AppDelegate.shared = oldDelegate
            AppModel.shared = oldModel
        }
        let model = try makeStartupModel(paths)
        let delegate = AppDelegate()
        delegate.launchUI(for: model, environment: [AppDelegate.launchedByCLIKey: "1"])
        let window = try XCTUnwrap(delegate.window)
        _ = window.setFrameAutosaveName("")
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        defer { window.orderOut(nil); model.shutdownControl() }
        await nextMainQueueTurn()
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(model.selected?.id, startupID)
        XCTAssertNil(model.sheet)
        XCTAssertFalse(model.claudeCache.isWorking)
        XCTAssertEqual(requests, [])
        try await run(delegate, model, window)
    }

    @MainActor private func nextMainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor private func openMainWindowFromMenu() throws {
        let item = try XCTUnwrap(NSApp.windowsMenu?.item(withTitle: "cchouse 主窗口"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }

    @MainActor func testCLIBackgroundFirstWindowRoutesAndMatrix() async throws {
        var rows: [StartupRouteRow] = []
        for fromDock in [true, false] {
            serve(["/latest": Reply(status: 503)])
            let paths = launchPaths()
            try seedLaunch(paths)
            try await withBackgroundWindow(paths) { delegate, model, window in
                @MainActor func record(_ id: String, _ entry: String) {
                    rows.append(.init(id: id, entry: entry, windowVisible: window.isVisible,
                                      sheet: model.sheet?.id ?? "—", latestRequests: requests.count,
                                      deferred: model.claudeSetupDeferred))
                }

                if fromDock {
                    record("cli-background", "CLI 后台启动")
                    XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
                } else {
                    try openMainWindowFromMenu()
                }
                await nextMainQueueTurn()
                XCTAssertTrue(window.isVisible)
                guard model.sheet?.id == AppModel.Sheet.claudeSetup.id else {
                    return XCTFail("\(fromDock ? "Dock" : "菜单") 首次显示缺少准备弹窗，请求为 \(requests)")
                }
                await waitForFailure(model)
                XCTAssertEqual(requests, ["/latest"])
                record(fromDock ? "first-window-dock" : "first-window-menu",
                       fromDock ? "Dock 首次打开" : "菜单首次打开")

                if fromDock { model.sheet = nil } else { model.deferClaudeCode() }
                try openMainWindowFromMenu()
                XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true))
                await nextMainQueueTurn()
                XCTAssertNil(model.sheet)
                XCTAssertFalse(model.claudeCache.isWorking)
                XCTAssertEqual(requests, ["/latest"])
                record(fromDock ? "reopen-after-dock" : "later-after-menu",
                       fromDock ? "关闭弹窗后再次打开" : "选择「稍后」后再次打开")
            }
        }
        guard rows.count == 5 else { return }
        try assertStartupMatrix(rows)
    }

    private func assertStartupMatrix(_ rows: [StartupRouteRow]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var markdown = """
        # 已有账号的 Claude Code 首窗矩阵

        由 ClaudeCacheTests 通过真实 AppDelegate 入口生成。各行使用合格底包和空宿主缓存，替身返回 HTTP 503 以便观察弹窗和请求次数。请求数按同一实例累计。

        | 状态 | 入口 | 主窗口可见 | 弹窗 | 请求数 | 已暂缓 |
        | --- | --- | --- | --- | --- | --- |

        """
        for row in rows {
            markdown += "| \(row.id) | \(row.entry) | \(row.windowVisible ? "是" : "否") | \(row.sheet) | \(row.latestRequests) | \(row.deferred ? "是" : "否") |\n"
        }
        let artifacts = [("claude-startup.json", try encoder.encode(rows) + Data("\n".utf8)),
                         ("claude-startup.md", Data(markdown.utf8))]
        for (name, data) in artifacts {
            let path = Self.uxDirectory.appendingPathComponent("matrix/\(name)")
            if ProcessInfo.processInfo.environment["CCH_UPDATE_GOLDEN"] == "1" {
                try data.write(to: path, options: .atomic)
            } else {
                XCTAssertEqual(try Data(contentsOf: path), data, name)
            }
        }
    }

    @MainActor func testCLIBackgroundFirstWindowNativeSnapshots() async throws {
        let paths = launchPaths()
        try seedLaunch(paths)
        let raw = Data(repeating: 42, count: 48 << 20)
        serve([
            "/latest": Reply(body: Data(version.utf8)),
            "/\(version)/manifest.json": try manifest(version, data: raw),
            "/\(version)/linux-arm64/claude": Reply(body: raw.prefix(7 << 20), hold: true),
        ])
        try await withBackgroundWindow(paths) { _, model, window in
            try openMainWindowFromMenu()
            await nextMainQueueTurn()
            _ = try XCTUnwrap(model.sheet, "首窗准备弹窗")
            await waitForCache(model) {
                guard case .working(_, let detail, let fraction) = $0 else { return false }
                return (fraction ?? 0) > 0 && detail?.contains("MB/s") == true
            }
            try assertStartupSnapshot("progress", window: window, hasSheet: true)
            model.cancelClaudeCode()
            await waitForCache(model) { $0 == .idle }

            serve(["/latest": Reply(status: 503)])
            model.downloadClaudeCode()
            await waitForFailure(model)
            try assertStartupSnapshot("retry", window: window, hasSheet: true)
            model.deferClaudeCode()
            XCTAssertTrue(model.claudeSetupDeferred)
            try assertStartupSnapshot("later", window: window, hasSheet: false)
            XCTAssertEqual(requests, ["/latest"])
        }
    }

    @MainActor private func assertStartupSnapshot(_ state: String, window: NSWindow, hasSheet: Bool) throws {
        // Let AppKit finish attaching/detaching the real SwiftUI sheet.
        RunLoop.main.run(until: Date().addingTimeInterval(0.55))
        XCTAssertEqual(window.attachedSheet != nil, hasSheet, state)
        let path = Self.uxDirectory.appendingPathComponent("shots/workspace-claude-startup-\(state).png")
        guard ProcessInfo.processInfo.environment["CCH_UPDATE_SHOTS"] == "1" else {
            let saved = try XCTUnwrap(NSImage(contentsOf: path), path.lastPathComponent)
            XCTAssertGreaterThan(saved.size.width, 0)
            return
        }

        let content = try XCTUnwrap(window.contentView)
        let workspace = try startupBitmap(content)
        let png: Data
        if let sheet = window.attachedSheet {
            let sheetContent = try XCTUnwrap(sheet.contentView)
            let modal = try startupBitmap(sheetContent)
            let modalRect = window.convertFromScreen(sheet.convertToScreen(sheetContent.convert(sheetContent.bounds, to: nil)))
            let image = NSImage(size: content.bounds.size, flipped: false) { rect in
                workspace.draw(in: rect)
                NSColor.black.withAlphaComponent(0.14).setFill()
                rect.fill(using: .sourceOver)
                modal.draw(in: modalRect)
                return true
            }
            let composite = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
            png = try XCTUnwrap(composite.representation(using: .png, properties: [:]))
        } else {
            png = try XCTUnwrap(workspace.representation(using: .png, properties: [:]))
        }
        try png.write(to: path, options: .atomic)
    }

    @MainActor private func startupBitmap(_ view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
        return bitmap
    }
}

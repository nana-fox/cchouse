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

    @MainActor private func seed(_ paths: CCHPaths, version: String) async throws {
        try DataLayout.prepare(paths.root)
        let source = paths.root.appendingPathComponent("seed")
        let raw = Data(version.utf8)
        try raw.write(to: source)
        try await makeCache(paths).installPinned(.raw(source), manifest: pinned(version, raw: raw, compressed: zstd(raw)))
    }

    @MainActor private func launch(_ paths: CCHPaths, raw: Data) throws -> AppModel {
        _ = NSApplication.shared
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
        var data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        data["claude_code"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            pinned("2.1.358", raw: raw, compressed: zstd(raw))))
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: JSONSerialization.data(withJSONObject: data))
        let worker = ControlledBackgroundWorker(newDiskID: manifest.diskID)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        if store.baseInfo == nil {
            let hash = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
            try raw.write(to: paths.baseDisk)
            try raw.write(to: paths.baseEFI)
            try BaseManifest(version: manifest.manifestVersion, diskID: manifest.diskID, diskSHA256: hash,
                             diskSize: UInt64(raw.count), efiSHA256: hash).encoded().write(to: paths.baseManifest)
            _ = try store.create(id: startupID, displayName: "已有环境", network: .offline,
                                 node: nil, secret: nil, probe: nil)
        }
        return try AppModel(paths: paths, secrets: MemorySecretStore(),
                            makeClaudeCache: { self.makeCache($0, retryDelays: [.zero]) },
                            baseSetupInputs: .init(manifest: manifest, indexSize: 1, downloader: worker,
                                                   provisioner: worker, guestBin: worker))
    }

    @MainActor private func waitForCache(_ model: AppModel) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while model.claudeCache.isWorking && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.claudeCache.isWorking)
    }

    @MainActor func testStartupFillsOnlyOlderCacheOnceWithoutBaseWork() async throws {
        for initial in [version, "2.1.358", "2.10.1"] {
            let paths = paths()
            try await seed(paths, version: initial)
            let raw = Data("new executable".utf8)
            serve(["/claude.zst": Reply(body: zstd(raw))])
            for _ in 0..<2 {
                let model = try launch(paths, raw: raw)
                defer { model.shutdownControl() }
                model.prepareRuntimeOnFirstWindow()
                model.prepareRuntimeOnFirstWindow()
                try await waitForCache(model)
                XCTAssertFalse(model.showsSetupPage)
                XCTAssertFalse(model.baseSetup.hasActiveWork)
                XCTAssertEqual(model.baseInfo?.diskID, model.baseSetup.manifest?.diskID)
                XCTAssertEqual(ClaudeCacheVerification.verifiedCurrent(in: paths), initial == version ? "2.1.358" : initial)
            }
            XCTAssertEqual(requests, initial == version ? ["/claude.zst"] : [])
        }
    }

    @MainActor func testStartupFailureLeavesOldCacheAndNextLaunchRetries() async throws {
        let raw = Data("new executable".utf8)
        let compressed = zstd(raw)
        for reply in [Reply(error: URLError(.notConnectedToInternet)), Reply(error: URLError(.timedOut)),
                      Reply(error: POSIXError(.ENOSPC)),
                      Reply(body: Data(repeating: 1, count: compressed.count))] {
            let paths = paths()
            try await seed(paths, version: version)
            serve(["/claude.zst": reply])
            do {
                let model = try launch(paths, raw: raw)
                defer { model.shutdownControl() }
                try await waitForCache(model)
                if case .failed = model.claudeCache.state {} else { XCTFail("Missing update failure") }
                XCTAssertTrue(model.canCreateAccount)
                XCTAssertEqual(ClaudeCacheVerification.verifiedCurrent(in: paths), version)
                XCTAssertEqual(requests, ["/claude.zst"])
                try assertNoStaging(in: paths)
            }
            serve(["/claude.zst": Reply(body: compressed)])
            let retried = try launch(paths, raw: raw)
            defer { retried.shutdownControl() }
            try await waitForCache(retried)
            XCTAssertEqual(ClaudeCacheVerification.verifiedCurrent(in: paths), "2.1.358")
        }
    }

    @MainActor func testStartupDownloadAllowsAccountsRelaunchAndQuitThenRetries() async throws {
        let paths = paths()
        try await seed(paths, version: version)
        let raw = Data("new executable".utf8)
        let requested = expectation(description: "payload started")
        serve(["/claude.zst": Reply(body: zstd(raw).prefix(5), onRequest: { requested.fulfill() }, hold: true)])
        do {
            let model = try launch(paths, raw: raw)
            defer { model.shutdownControl() }
            await fulfillment(of: [requested], timeout: 3)
            XCTAssertTrue(model.claudeCache.isWorking)
            XCTAssertTrue(model.canShowAccountEntry(.new))
            XCTAssertTrue(model.canShowAccountEntry(.restore))
            XCTAssertNil(model.welcomeDisabledReason)
            XCTAssertEqual(model.newAccountHelp, "新建环境（⌘N）")
            XCTAssertEqual(model.restoreBackupHelp, "从备份恢复环境（⇧⌘R）")
            XCTAssertNil(try XCTUnwrap(model.runtime(startupID)).powerControl.startRefusal)
            XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot()), .allowNow)
            XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot(forMenuQuit: true)), .allowNow)
            model.downloadClaudeCode()
            model.prepareRuntimeOnFirstWindow()
            await withCheckedContinuation { continuation in model.stopAll { continuation.resume() } }
            XCTAssertEqual(requests, ["/claude.zst"])
            XCTAssertEqual(ClaudeCacheVerification.verifiedCurrent(in: paths), version)
            try assertNoStaging(in: paths)
        }
        serve(["/claude.zst": Reply(body: zstd(raw))])
        let model = try launch(paths, raw: raw)
        defer { model.shutdownControl() }
        try await waitForCache(model)
        XCTAssertEqual(ClaudeCacheVerification.verifiedCurrent(in: paths), "2.1.358")
    }

    @MainActor func testMissingVersionStillBlocksDuringFirstDownload() throws {
        let model = try launch(paths(), raw: Data("disk".utf8))
        defer { model.shutdownControl() }
        model.claudeCache.setStateForTesting(.working(title: "下载", detail: nil, fraction: 0))
        XCTAssertFalse(model.canShowAccountEntry(.new))
        XCTAssertFalse(model.canShowAccountEntry(.restore))
        XCTAssertEqual(model.welcomeDisabledReason, "正在下载 Claude Code，完成后可用")
        XCTAssertEqual(AppUpdateRelaunchGate.evaluate(model.updateActivitySnapshot()), .deferUntilIdle(reason: "下载 Claude Code"))
    }

    @MainActor func testBackgroundUpdateLeavesAccountStartReserve() async throws {
        let paths = paths()
        try await seed(paths, version: version)
        let cache = makeCache(paths)
        let raw = Data("new executable".utf8)
        let pin = try pinned("2.1.358", raw: raw, compressed: zstd(raw))
        serve([:])
        cache.updateIfOlder(than: pin, availableBytes: HostDiskSpaceGuard.criticalBytes + pin.rawSizeBytes + pin.zstSizeBytes - 1)
        XCTAssertFalse(cache.isWorking)
        XCTAssertTrue(cache.isInstalled)
        XCTAssertEqual(ClaudeCacheVerification.verifiedCurrent(in: paths), version)
        XCTAssertEqual(requests, [])
        try assertNoStaging(in: paths)
    }

    @MainActor func testManualCheckRejectsOlderReleaseAndPrerelease() async throws {
        let paths = paths()
        try await seed(paths, version: version)
        let cache = makeCache(paths)
        for lower in ["2.1.99", "2.1.334-preview.9"] {
            let raw = Data(lower.utf8)
            serve(["/latest": Reply(body: raw), "/\(lower)/manifest.json": try manifest(lower, data: raw),
                   "/\(lower)/linux-arm64/claude": Reply(body: raw)])
            let ok = await ensure(cache)
            XCTAssertTrue(ok)
            XCTAssertEqual(requests, ["/latest"])
            XCTAssertEqual(ClaudeCacheVerification.verifiedCurrent(in: paths), version)
        }
    }

    @MainActor func testManualDownloadRechecksAfterConcurrentPublication() async throws {
        let paths = paths()
        try await seed(paths, version: version)
        try await seed(paths, version: "2.1.360")
        try Data((version + "\n").utf8).write(to: paths.claudeCurrentFile)
        let cache = makeCache(paths)
        let raw = Data("manual".utf8)
        serve(["/latest": Reply(body: Data("2.1.359".utf8)),
               "/2.1.359/manifest.json": try manifest("2.1.359", data: raw),
               "/2.1.359/linux-arm64/claude": Reply(body: raw, onRequest: {
                   // Another writer switches current while the manual response is still in flight.
                   do { try FileOps.writeAtomically(Data("2.1.360\n".utf8), to: paths.claudeCurrentFile) }
                   catch { XCTFail("Marker switch failed: \(error)") }
               })])
        let ok = await ensure(cache)
        XCTAssertTrue(ok)
        XCTAssertEqual(ClaudeCacheVerification.verifiedCurrent(in: paths), "2.1.360")
        XCTAssertFalse(fm.fileExists(atPath: binary("2.1.359", in: paths).path))
        try assertNoStaging(in: paths)
    }

    @MainActor func testConcurrentPinnedWritersKeepHighestAndCleanStaging() async throws {
        let paths = paths()
        try await seed(paths, version: version)
        let source = paths.root.appendingPathComponent("seed")
        let raw = Data(version.utf8)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for patch in (340...359).reversed() {
                let pin = try pinned("2.1.\(patch)", raw: raw, compressed: zstd(raw))
                group.addTask { try await ClaudeCacheStorage.installPinned(.raw(source), manifest: pin, in: paths) }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(ClaudeCacheVerification.verifiedCurrent(in: paths), "2.1.359")
        XCTAssertEqual(try Data(contentsOf: binary(version, in: paths)), raw)
        try assertNoStaging(in: paths)
    }

    private func pinned(_ version: String, raw: Data, compressed: Data) throws -> ClaudeCodePinned {
        func hash(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        return try JSONDecoder().decode(ClaudeCodePinned.self, from: JSONSerialization.data(withJSONObject: [
            "version": version, "allowed_hosts": ["downloads.claude.ai"],
            "zst_url": "https://downloads.claude.ai/claude-code-releases/claude.zst", "zst_size_bytes": compressed.count,
            "zst_sha256": hash(compressed),
            "raw_url": "https://downloads.claude.ai/claude-code-releases/claude", "raw_size_bytes": raw.count, "raw_sha256": hash(raw),
        ]))
    }

    private struct Reply {
        var status = 200
        var body = Data()
        var onRequest: (() -> Void)?
        var hold = false
        var error: Error? = nil
    }

    private final class ReleaseProtocol: URLProtocol, @unchecked Sendable {
        struct Server {
            var routes: [String: Reply] = [:]
            var sequences: [String: [Reply]] = [:]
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
                if var queue = server.sequences[path], !queue.isEmpty {
                    let next = queue.removeFirst()
                    server.sequences[path] = queue
                    return next
                }
                return server.routes[path] ?? Reply(status: 404)
            }
            if let error = reply.error, reply.body.isEmpty {
                reply.onRequest?()
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
            let headers = (reply.error != nil && !reply.body.isEmpty) ? ["Content-Type": "application/octet-stream"] : nil
            let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                           headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for offset in stride(from: 0, to: reply.body.count, by: 32 << 10) {
                let end = min(offset + (32 << 10), reply.body.count)
                client?.urlProtocol(self, didLoad: reply.body.subdata(in: offset..<end))
            }
            reply.onRequest?()
            if let error = reply.error {
                let client = self.client
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            } else if !reply.hold {
                client?.urlProtocolDidFinishLoading(self)
            }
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

    @MainActor private func makeCache(_ paths: CCHPaths,
                                      retryDelays: [Duration] = TransientNetworkRetry.defaultDelays) -> ClaudeCache {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReleaseProtocol.self]
        return ClaudeCache(paths: paths, configuration: config, retryDelays: retryDelays)
    }

    private func serve(_ routes: [String: Reply], sequences: [String: [Reply]] = [:]) {
        ReleaseProtocol.server.withLock { $0 = .init(routes: routes, sequences: sequences) }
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
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: paths.claudeVersionsDir.path).sorted(), ["2.1.332", "2.1.333", version])
        // Only startup recovery under the single-instance lock knows no guest can still use either version.
        try Data("partial".utf8).write(to: paths.claudeCacheDir.appendingPathComponent(".current.123.456.tmp"))
        ClaudeCacheStorage.cleanOrphanInstalls(in: paths)
        try assertNoStaging(in: paths)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: paths.claudeVersionsDir.path), [version])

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

    @MainActor func testTransientURLErrorRetriesMetadataAndBinaryDownloadWithTempCleanup() async throws {
        let paths = paths()
        let cache = makeCache(paths, retryDelays: [.zero, .zero])
        let raw = Data("claude binary payload for retry test".utf8)
        let compressed = zstd(raw)
        let tls9816 = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorSecureConnectionFailed,
            userInfo: ["_kCFStreamErrorDomainKey": 3, "_kCFStreamErrorCodeKey": -9816]
        )

        serve(
            [
                "/\(version)/manifest.json": try manifest(version, data: raw),
                "/\(version)/manifest.zst.json": try manifest(version, data: compressed),
            ],
            sequences: [
                "/latest": [
                    Reply(error: tls9816),
                    Reply(body: Data((version + "\n").utf8)),
                ],
                "/\(version)/linux-arm64/claude.zst": [
                    // Partial body written to temp file before connection drops; retry must unlink before O_EXCL.
                    Reply(body: compressed.prefix(max(1, compressed.count / 2)), error: URLError(.networkConnectionLost)),
                    Reply(body: compressed),
                ],
            ]
        )

        let installed = await ensure(cache)
        XCTAssertTrue(installed, "\(cache.state)")
        XCTAssertEqual(cache.installedVersion, version)
        XCTAssertEqual(try Data(contentsOf: binary(version, in: paths)), raw)
        XCTAssertEqual(requests, [
            "/latest",
            "/latest",
            "/\(version)/manifest.json",
            "/\(version)/manifest.zst.json",
            "/\(version)/linux-arm64/claude.zst",
            "/\(version)/linux-arm64/claude.zst",
        ])
        try assertNoStaging(in: paths)
    }

    @MainActor func testNonTransientErrorsDoNotRetry() async throws {
        let paths = paths()
        let cache = makeCache(paths, retryDelays: [.zero, .zero])

        // HTTP 404 on metadata fails immediately without retrying.
        serve(["/latest": Reply(status: 404)])
        let notFound = await ensure(cache)
        XCTAssertFalse(notFound)
        XCTAssertEqual(requests, ["/latest"])
        cache.clearError()

        // HTTP 500 on metadata fails immediately without retrying.
        serve(["/latest": Reply(status: 500)])
        let serverError = await ensure(cache)
        XCTAssertFalse(serverError)
        XCTAssertEqual(requests, ["/latest"])
        cache.clearError()

        // HTTP 404 on binary fails immediately without retrying.
        let raw = Data("raw binary".utf8)
        serve([
            "/latest": Reply(body: Data(version.utf8)),
            "/\(version)/manifest.json": try manifest(version, data: raw),
            "/\(version)/linux-arm64/claude": Reply(status: 404),
        ])
        let missingBinary = await ensure(cache)
        XCTAssertFalse(missingBinary)
        XCTAssertEqual(requests, [
            "/latest",
            "/\(version)/manifest.json",
            "/\(version)/manifest.zst.json",
            "/\(version)/linux-arm64/claude",
        ])
        try assertNoStaging(in: paths)
    }
}

// MARK: First-window routing and UX evidence through the real AppDelegate UI phase

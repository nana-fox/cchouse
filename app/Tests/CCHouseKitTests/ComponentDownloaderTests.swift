import CCHCore
import CryptoKit
import Foundation
import Network
import XCTest
import os
@testable import CCHouseKit

#if DEBUG
final class ComponentDownloaderTests: XCTestCase {
    private struct Fixture {
        let paths: CCHPaths
        let resources: URL
        let index = Data("bundled signed Packages index".utf8)

        func cache(_ bytes: Data) -> URL { paths.downloadsSHA256Dir.appendingPathComponent(sha256Hex(bytes)) }
        func part(_ bytes: Data) -> URL { paths.downloadsPartDir.appendingPathComponent(sha256Hex(bytes) + ".part") }
        func downloader(_ origin: HTTPOrigin) -> ComponentDownloader {
            ComponentDownloader(paths: paths, resources: resources, loopbackOriginForTesting: origin.url)
        }
    }

    private struct Package {
        let name: String
        var archive = "debian_main"
        var payload: Data? = nil
        var body: Data { payload ?? Data("Debian package \(name)".utf8) }
        var filename: String { "\(name)_1_arm64.deb" }
        var poolPath: String { "pool/main/\(filename)" }
    }

    private static let image = Data("signed Debian image fixture".utf8)
    private static let compressed = Data("Claude compressed fixture".utf8)
    private static let raw = Data("Claude raw fallback fixture bytes".utf8)
    private static let timestamp = "20261203T000000Z"
    private let package = Package(name: "demo")

    private func fixture() throws -> Fixture {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
        let paths = CCHPaths(root: scratch.appendingPathComponent("home"))
        let resources = scratch.appendingPathComponent("resources")
        let fixture = Fixture(paths: paths, resources: resources)
        try DataLayout.prepare(paths.root)
        for dir in [paths.downloadsSHA256Dir, paths.downloadsPartDir, resources.appendingPathComponent("guest")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try fixture.index.write(to: resources.appendingPathComponent("guest/Packages.gz"))
        return fixture
    }

    private func manifest(_ fixture: Fixture, image: Data = image, compressed: Data = compressed,
                          packages: [Package]? = nil, snapshotLimit: Int = 2,
                          snapshotBase: String = "https://snapshot.debian.org/archive",
                          required: UInt64 = 1, schema: Int = 1, version: String = "test") throws -> RuntimeManifest {
        func mirror(_ host: String) -> [String: Any] {
            ["base_url": "https://\(host)/base", "allowed_hosts": [host, "CDN.TEST"]]
        }
        return try JSONDecoder().decode(RuntimeManifest.self, from: JSONSerialization.data(withJSONObject: [
            "schema_version": schema, "manifest_version": version, "disk_id": sha256Hex(image), "required_free_bytes": required,
            "mirrors": [
                "debian_cloud": [mirror("cloud.test")],
                "debian_main": [mirror("first.test"), mirror("second.test")],
                "debian_security": [mirror("security.test")],
                "snapshot": ["base_url": snapshotBase, "allowed_hosts": ["snapshot.debian.org"],
                             "timestamp": Self.timestamp, "max_concurrency": snapshotLimit],
            ],
            "debian_image": ["build": "test", "relative_path": "image", "sha256": sha256Hex(image), "size_bytes": image.count],
            "packages_index": ["resource": "guest/Packages.gz", "sha256": sha256Hex(fixture.index)],
            "deb_packages": (packages ?? [package]).map {
                ["name": $0.name, "version": "1", "arch": "arm64", "archive": $0.archive, "pool_path": $0.poolPath,
                 "filename": $0.filename, "size_bytes": $0.body.count, "sha256": sha256Hex($0.body)]
            },
            "claude_code": [
                "version": "2.1.334", "zst_url": "https://claude.test/claude.zst", "zst_size_bytes": compressed.count,
                "zst_sha256": sha256Hex(compressed), "raw_url": "https://claude.test/claude", "raw_size_bytes": Self.raw.count,
                "raw_sha256": sha256Hex(Self.raw), "allowed_hosts": ["claude.test"],
            ],
        ]))
    }

    private func server(_ respond: @escaping @Sendable (HTTPOrigin.Request) -> HTTPOrigin.Response) throws -> HTTPOrigin {
        let server = try HTTPOrigin(respond: respond)
        addTeardownBlock { server.stop() }
        return server
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for fixture state")
        throw URLError(.timedOut)
    }

    private func assertProgress(_ events: [ComponentDownloadProgress], total: UInt64,
                                cached: UInt64? = nil, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(events.isEmpty, file: file, line: line)
        XCTAssertTrue(events.allSatisfy {
            $0.totalBytes == total && $0.completedBytes <= total && $0.bytesPerSecond.isFinite && $0.bytesPerSecond >= 0
        }, file: file, line: line)
        XCTAssertEqual(events.map(\.completedBytes), events.map(\.completedBytes).sorted(), file: file, line: line)
        XCTAssertEqual(events.last?.completedBytes, total, file: file, line: line)
        if let cached { XCTAssertEqual(events.first?.completedBytes, cached, file: file, line: line) }
    }

    @MainActor
    func testUpgradeDownloadsOnlyMissingOrCorruptChromiumUnlessPaused() async throws {
        let fixture = try fixture(), chromium = Package(name: "chromium", archive: "debian_security")
        let common = Package(name: "chromium-common", archive: "debian_security")
        let manifest = try manifest(fixture, packages: [package, chromium, common], version: "13.20261211.1")
        let upgrade = AccountUpgrade(manifest: manifest, paths: fixture.paths, id: AccountID("upgrade")!)
        let origin = try server { request in
            .init(body: request.path.hasSuffix(common.filename) ? common.body : chromium.body)
        }
        let downloader = fixture.downloader(origin)
        let missing = await ComponentDownloader.browserPackagesCached(upgrade)
        XCTAssertFalse(missing)
        let paused = try await upgrade.preparePackages(using: downloader, downloadsAllowed: { false })
        XCTAssertFalse(paused)
        XCTAssertTrue(origin.requests.isEmpty)
        let ready = try await upgrade.preparePackages(using: downloader, downloadsAllowed: { true })
        XCTAssertTrue(ready)
        XCTAssertEqual(origin.requests.count, 2)
        XCTAssertTrue(origin.requests.allSatisfy { $0.path.hasPrefix("/security.test/") })
        let cached = try await upgrade.preparePackages(using: downloader, downloadsAllowed: { false })
        XCTAssertTrue(cached)
        let hit = await ComponentDownloader.browserPackagesCached(upgrade)
        XCTAssertTrue(hit)
        try Data(repeating: 0, count: common.body.count).write(to: fixture.cache(common.body))
        let corrupt = await ComponentDownloader.browserPackagesCached(upgrade)
        XCTAssertFalse(corrupt)
        XCTAssertEqual(origin.requests.count, 2)
        let repaired = try await upgrade.preparePackages(using: downloader, downloadsAllowed: { true })
        XCTAssertTrue(repaired)
        XCTAssertEqual(origin.requests.count, 3)
        XCTAssertEqual(try Data(contentsOf: fixture.cache(common.body)), common.body)
        XCTAssertEqual(try Data(contentsOf: fixture.cache(chromium.body)), chromium.body)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cache(package.body).path))
    }

    @MainActor
    func testUpgradeRetriesTransientOnlyAndRechecksPause() async throws {
        let fixture = try fixture(), chromium = Package(name: "chromium", archive: "debian_security")
        let common = Package(name: "chromium-common", archive: "debian_security")
        let manifest = try manifest(fixture, packages: [chromium, common], version: "13.20261211.1")
        let upgrade = AccountUpgrade(manifest: manifest, paths: fixture.paths, id: AccountID("upgrade")!)
        try FileOps.writeAtomically(common.body, to: fixture.cache(common.body), mode: 0o600)
        for status in [500, 404, 200] {
            let source = try server { _ in .init(status: status, body: Data(repeating: 0, count: chromium.body.count)) }
            do {
                _ = try await upgrade.preparePackages(using: fixture.downloader(source), retryDelays: [.zero],
                                                      downloadsAllowed: { true })
                XCTFail("Bad sources admitted")
            } catch let failure as ComponentDownloader.Failure {
                XCTAssertEqual(failure.isTransientNetworkFailure, status == 500)
            }
            XCTAssertEqual(source.requests.count, status == 500 ? 4 : 2)
        }
        let transient = try server { _ in .init(status: 500) }
        let ready = try await upgrade.preparePackages(using: fixture.downloader(transient), retryDelays: [.zero],
                                                      downloadsAllowed: { transient.requests.isEmpty })
        XCTAssertFalse(ready)
        XCTAssertEqual(transient.requests.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cache(chromium.body).path))
    }

    func testCacheHitsAndTamperedOrSymlinkedFilesAreDownloadedAgain() async throws {
        let fixture = try fixture()
        let manifest = try manifest(fixture)
        let body = package.body
        let origin = try server { request in
            HTTPOrigin.Response(body: request.path.hasPrefix("/cloud.test") ? Self.image : body)
        }
        let downloader = fixture.downloader(origin)
        let initial = try await downloader.prepareSystemComponents(manifest) { _ in }
        XCTAssertEqual(initial.debianImage, fixture.cache(Self.image))
        XCTAssertEqual(initial.packagesIndex, fixture.cache(fixture.index))
        XCTAssertEqual(initial.debPackages[package.filename], fixture.cache(body))
        XCTAssertEqual(origin.requests.count, 2)

        let total = UInt64(Self.image.count + fixture.index.count + body.count)
        let events = OSAllocatedUnfairLock(initialState: [ComponentDownloadProgress]())
        let hit = try await downloader.prepareSystemComponents(manifest) { event in events.withLock { $0.append(event) } }
        XCTAssertEqual(hit, initial)
        XCTAssertEqual(origin.requests.count, 2)
        assertProgress(events.withLock { $0 }, total: total, cached: total)
        XCTAssertEqual(try permissions(initial.debianImage), 0o600)
        XCTAssertEqual(try permissions(fixture.paths.downloadsSHA256Dir), 0o700)

        try Data(repeating: 0, count: Self.image.count).write(to: initial.debianImage)
        let outside = fixture.resources.appendingPathComponent("outside")
        try body.write(to: outside)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: outside.path)
        let packageFile = try XCTUnwrap(initial.debPackages[package.filename])
        try FileManager.default.removeItem(at: packageFile)
        try FileManager.default.createSymbolicLink(at: packageFile, withDestinationURL: outside)
        _ = try await downloader.prepareSystemComponents(manifest) { _ in }
        XCTAssertEqual(origin.requests.count, 4)
        XCTAssertEqual(try Data(contentsOf: initial.debianImage), Self.image)
        XCTAssertEqual(try Data(contentsOf: packageFile), body)
        XCTAssertEqual(try permissions(outside), 0o644)
    }

    func testManifestAndSpaceAreValidatedBeforeCacheOrNetwork() async throws {
        let fixture = try fixture()
        let origin = try server { _ in .init(status: 500) }
        let queried = OSAllocatedUnfairLock(initialState: [URL]())
        let downloader = ComponentDownloader(paths: fixture.paths, resources: fixture.resources, loopbackOriginForTesting: origin.url) { root in
            queried.withLock { $0.append(root) }
            return 987_654_321
        }
        do {
            _ = try await downloader.prepareSystemComponents(manifest(fixture, schema: 99)) { _ in }
            XCTFail("Invalid manifest passed preflight")
        } catch RuntimeManifest.ValidationError.unsupportedSchemaVersion(99) {}
        XCTAssertEqual(queried.withLock { $0 }, [])

        do {
            _ = try await downloader.prepareClaudeCode(manifest(fixture, required: 2_123_456_789)) { _ in }
            XCTFail("Insufficient disk space passed preflight")
        } catch let error as ComponentDownloader.Failure {
            XCTAssertEqual(error, .insufficientDiskSpace(required: 2_123_456_789, available: 987_654_321))
            XCTAssertTrue(error.localizedDescription.contains("2.123456789 GB"))
            XCTAssertTrue(error.localizedDescription.contains("0.987654321 GB"))
        }
        XCTAssertEqual(queried.withLock { $0 }, [fixture.paths.root])
        XCTAssertEqual(origin.requests.count, 0)
    }

    func testZeroImportantUsageIsMeasuredAgainOnTheSameVolume() throws {
        let root = try fixture().paths.root
        // The data directory may not exist yet; both readings use its nearest existing parent.
        let absent = root.appendingPathComponent("absent/home")
        func available(important: Int64?, volume: UInt64?) throws -> (bytes: UInt64, measured: [String]) {
            var measured: [String] = []
            let bytes = try ComponentFiles.availableBytes(at: absent, importantUsage: { measured.append($0.path); return important }) {
                measured.append($0.path)
                guard let volume else { throw POSIXError(.EACCES) }
                return volume
            }
            return (bytes, measured)
        }
        // Volumes mounted with nobrowse and network shares report zero although they have room.
        let hidden = try available(important: 0, volume: 79_000_000_000)
        XCTAssertEqual(hidden.bytes, 79_000_000_000)
        XCTAssertEqual(hidden.measured, [root.path, root.path])
        // A full volume stays full.
        XCTAssertEqual(try available(important: 0, volume: 0).bytes, 0)
        XCTAssertEqual(try available(important: 0, volume: 4096).bytes, 4096)
        // A normal volume keeps the first reading, purgeable space included.
        let normal = try available(important: 5_000, volume: 1_000)
        XCTAssertEqual(normal.bytes, 5_000)
        XCTAssertEqual(normal.measured, [root.path])
        XCTAssertEqual(try available(important: nil, volume: 1_000).bytes, 1_000)
        for important in [Int64(0), nil] {
            XCTAssertThrowsError(try available(important: important, volume: nil)) {
                XCTAssertEqual(($0 as? POSIXError)?.code, .EACCES)
            }
        }
    }

    func testMirrorOrderWithMissingDirtyAndThrottledSourcesReportsSafeDiagnosis() async throws {
        let fixture = try fixture()
        let manifest = try manifest(fixture)
        let packageSize = package.body.count
        let origin = try server { request in
            if request.path.hasPrefix("/cloud.test") { return .init(body: Self.image) }
            if request.path.hasPrefix("/first.test") { return .init(status: 404) }
            if request.path.hasPrefix("/second.test") { return .init(body: Data(repeating: 0, count: packageSize)) }
            return .init(status: 503)
        }
        let events = OSAllocatedUnfairLock(initialState: [ComponentDownloadProgress]())
        do {
            _ = try await fixture.downloader(origin).prepareSystemComponents(manifest) { event in
                events.withLock { $0.append(event) }
            }
            XCTFail("Exhausted mirrors should throw")
        } catch ComponentDownloader.Failure.sourcesExhausted(let failures) {
            XCTAssertEqual(failures, [
                .init(host: "first.test", statusOrReason: "HTTP 404"),
                .init(host: "second.test", statusOrReason: "SHA-256 校验失败"),
                .init(host: "snapshot.debian.org", statusOrReason: "HTTP 503"),
            ])
        }
        let requests = origin.requests.filter { !$0.path.hasPrefix("/cloud.test") }
        XCTAssertEqual(requests.map(\.path), [
            "/first.test/base/\(package.poolPath)", "/second.test/base/\(package.poolPath)",
        ] + Array(repeating: "/snapshot.debian.org/archive/debian/\(Self.timestamp)/\(package.poolPath)", count: 3))
        XCTAssertEqual(events.withLock { $0.filter(\.isSwitchingSource).count }, 2)
        XCTAssertGreaterThanOrEqual(requests[3].time - requests[2].time, 0.2)
        XCTAssertGreaterThanOrEqual(requests[4].time - requests[3].time, 0.45)
    }

    func testSnapshotLimitIsSharedAcrossPreparationsAndRetryAfterIsHonored() async throws {
        let first = try fixture()
        let second = try fixture()
        let firstPackages = [Package(name: "retry"), Package(name: "alpha"), Package(name: "beta")]
        let secondPackages = (0..<5).map { Package(name: "security\($0)", archive: "debian_security") }
        let expected = Dictionary(uniqueKeysWithValues: (firstPackages + secondPackages).map { ($0.filename, $0.body) })
        let retried = OSAllocatedUnfairLock(initialState: false)
        let origin = try server { request in
            if request.path.hasPrefix("/cloud.test") { return .init(body: Self.image) }
            guard request.path.hasPrefix("/snapshot.debian.org") else { return .init(status: 410, delay: 0.12) }
            if request.path.hasSuffix("/retry_1_arm64.deb"), retried.withLock({ retry in
                defer { retry = true }
                return !retry
            }) {
                return .init(status: 503, headers: ["Retry-After": "1"])
            }
            return .init(body: expected[request.path.split(separator: "/").last.map(String.init) ?? ""] ?? Data(),
                         delay: 0.18)
        }
        let firstManifest = try manifest(first, packages: firstPackages)
        let secondManifest = try manifest(second, packages: secondPackages, snapshotBase: "https://snapshot.debian.org/")
        async let firstResult = first.downloader(origin).prepareSystemComponents(firstManifest) { _ in }
        async let secondResult = second.downloader(origin).prepareSystemComponents(secondManifest) { _ in }
        let (a, b) = try await (firstResult, secondResult)
        XCTAssertEqual(a.debPackages.count, firstPackages.count)
        XCTAssertEqual(b.debPackages.count, secondPackages.count)
        XCTAssertEqual(origin.maxConcurrent(snapshot: true), 2)
        XCTAssertEqual(origin.maxConcurrent(snapshot: false), 4)
        let archive = "/snapshot.debian.org/archive/"
        let requests = origin.requests
        XCTAssertTrue(requests.contains { $0.path == "\(archive)debian-security/\(Self.timestamp)/\(secondPackages[0].poolPath)" })
        let retries = requests.filter { $0.path == "\(archive)debian/\(Self.timestamp)/\(firstPackages[0].poolPath)" }
        XCTAssertEqual(retries.count, 2)
        XCTAssertGreaterThanOrEqual(retries[1].time - retries[0].time, 0.95)
    }

    func testSnapshotLimitOfOneIsRespected() async throws {
        let fixture = try fixture()
        let packages = (0..<4).map { Package(name: "parallel\($0)") }
        let bodies = Dictionary(uniqueKeysWithValues: packages.map { ($0.filename, $0.body) })
        let origin = try server { request in
            if request.path.hasPrefix("/cloud.test") { return .init(body: Self.image) }
            guard request.path.hasPrefix("/snapshot.debian.org") else { return .init(status: 404) }
            return .init(body: bodies[request.path.split(separator: "/").last.map(String.init) ?? ""] ?? Data(), delay: 0.08)
        }
        _ = try await fixture.downloader(origin).prepareSystemComponents(manifest(fixture, packages: packages, snapshotLimit: 1)) { _ in }
        XCTAssertEqual(origin.maxConcurrent(snapshot: true), 1)
    }

    func testEachRedirectHopIsCheckedBeforeContactingDestination() async throws {
        let fixture = try fixture()
        let manifest = try manifest(fixture)
        let body = package.body
        var credentials = URLComponents(string: "https://cdn.test/final")!
        credentials.user = "fixture"
        credentials.password = "placeholder"
        for destination in [
            "http://cdn.test/final", "https://other.test/final",
            "https://cdn.test:444/final", try XCTUnwrap(credentials.string),
        ] {
            let origin = try server { request in
                switch request.path {
                case "/cloud.test/base/image": return .init(status: 302, headers: ["Location": "https://cdn.test:443/hop"])
                case "/cdn.test/hop": return .init(status: 302, headers: ["Location": destination])
                default: return .init(body: body)
                }
            }
            do {
                _ = try await fixture.downloader(origin).prepareSystemComponents(manifest) { _ in }
                XCTFail("Unsafe redirect was accepted")
            } catch ComponentDownloader.Failure.sourcesExhausted(let failures) {
                XCTAssertEqual(failures, [.init(host: "cloud.test", statusOrReason: "重定向未通过安全检查")])
            }
            XCTAssertEqual(origin.requests.filter { $0.path == "/cdn.test/hop" }.count, 1)
            XCTAssertFalse(origin.requests.contains { $0.path.hasSuffix("/final") })
        }
    }

    func testAllowedRedirectsDoNotReplayCookies() async throws {
        let fixture = try fixture()
        let body = package.body
        let origin = try server { request in
            switch request.path {
            case "/cloud.test/base/image":
                return .init(status: 302, headers: [
                    "Location": "https://cdn.test:443/hop", "Set-Cookie": "fixture=discard; Path=/",
                ])
            case "/cdn.test/hop": return .init(status: 302, headers: ["Location": "https://cloud.test/final"])
            case "/cloud.test/final": return .init(body: Self.image)
            default: return .init(body: body)
            }
        }
        let result = try await fixture.downloader(origin).prepareSystemComponents(manifest(fixture)) { _ in }
        XCTAssertEqual(try Data(contentsOf: result.debianImage), Self.image)
        let hops = origin.requests.filter { $0.path.hasSuffix("/hop") || $0.path.hasSuffix("/final") }
        XCTAssertEqual(hops.map(\.path), ["/cdn.test/hop", "/cloud.test/final"])
        XCTAssertTrue(hops.allSatisfy { $0.headers["cookie"] == nil && $0.headers["authorization"] == nil })
    }

    func testClaudeResumesInterruptedRepresentationWithoutSwitchingToRaw() async throws {
        let offset = 1 << 20
        let body = Data(repeating: 42, count: 20_000_001)
        let fixture = try fixture()
        let manifest = try manifest(fixture, compressed: body)
        let origin = try server { request in
            guard request.path.hasSuffix(".zst") else { return .init(body: Self.raw) }
            if request.headers["range"] == nil {
                return .shortBody(body.prefix(offset))
            }
            return .init(status: 206, headers: ["Content-Range": "bytes \(offset)-\(body.count - 1)/\(body.count)"],
                         body: body.suffix(from: offset))
        }
        let prepared = try await fixture.downloader(origin).prepareClaudeCode(manifest) { _ in }
        XCTAssertEqual(prepared, .zst(fixture.cache(body)))
        XCTAssertEqual(origin.requests.map(\.path), Array(repeating: "/claude.test/claude.zst", count: 2))
        XCTAssertEqual(origin.requests.map { $0.headers["range"] }, [nil, "bytes=\(offset)-"])
        XCTAssertEqual(try Data(contentsOf: fixture.cache(body)), body)
    }

    func testClaudeFallsBackToRawOnlyWhenCompressedIsMissing() async throws {
        let fixture = try fixture()
        let manifest = try manifest(fixture)
        let events = OSAllocatedUnfairLock(initialState: [ComponentDownloadProgress]())
        let origin = try server { request in
            request.path.hasSuffix(".zst") ? .init(status: 410) : .init(body: Self.raw)
        }
        let prepared = try await fixture.downloader(origin).prepareClaudeCode(manifest) { event in
            events.withLock { $0.append(event) }
        }
        XCTAssertEqual(prepared, .raw(fixture.cache(Self.raw)))
        XCTAssertEqual(origin.requests.map(\.path), ["/claude.test/claude.zst", "/claude.test/claude"])
        assertProgress(events.withLock { $0 }, total: UInt64(Self.raw.count))
        XCTAssertTrue(events.withLock { $0.contains(where: \.isSwitchingSource) })

        let cacheOrigin = try server { _ in .init(status: 500) }
        let reused = try await fixture.downloader(cacheOrigin).prepareClaudeCode(manifest) { _ in }
        XCTAssertEqual(reused, prepared)
        XCTAssertTrue(cacheOrigin.requests.isEmpty)
        try FileManager.default.removeItem(at: fixture.cache(Self.raw))

        let dirty = try server { _ in .init(body: Data(repeating: 0, count: Self.compressed.count)) }
        do {
            _ = try await fixture.downloader(dirty).prepareClaudeCode(manifest) { _ in }
            XCTFail("A dirty compressed release was accepted")
        } catch ComponentDownloader.Failure.sourcesExhausted(let failures) {
            XCTAssertEqual(failures, [.init(host: "claude.test", statusOrReason: "SHA-256 校验失败")])
        }
        XCTAssertEqual(dirty.requests.map(\.path), ["/claude.test/claude.zst"])
    }

    func testRangeResumeResetAndUnsatisfiableRetry() async throws {
        let payload = Data(repeating: 73, count: 20_000_001)
        let offset = 1 << 20
        let packageBody = package.body
        let range = "bytes=\(offset)-"
        for status in [206, 200, 416] {
            let fixture = try fixture()
            let manifest = try manifest(fixture, image: payload)
            try payload.prefix(offset).write(to: fixture.part(payload))
            let events = OSAllocatedUnfairLock(initialState: [ComponentDownloadProgress]())
            let origin = try server { request in
                guard request.path.hasPrefix("/cloud.test") else { return .init(body: packageBody) }
                guard request.headers["range"] != nil else { return .init(body: payload) }
                switch status {
                case 206:
                    return .init(status: 206, headers: ["Content-Range": "bytes \(offset)-\(payload.count - 1)/\(payload.count)"],
                                 body: payload.suffix(from: offset))
                case 416: return .init(status: 416, headers: ["Content-Range": "bytes */\(payload.count)"])
                default: return .init(body: payload)
                }
            }
            let result = try await fixture.downloader(origin).prepareSystemComponents(manifest) { event in
                events.withLock { $0.append(event) }
            }
            XCTAssertEqual(try Data(contentsOf: result.debianImage), payload)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.part(payload).path))
            let requests = origin.requests.filter { $0.path.hasPrefix("/cloud.test") }
            XCTAssertEqual(requests.map { $0.headers["range"] }, status == 416 ? [range, nil] : [range])
            let progress = events.withLock { $0 }
            let unconfirmed = try XCTUnwrap(progress.firstIndex { !$0.isResumeProgressConfirmed })
            XCTAssertEqual(unconfirmed, 0)
            XCTAssertTrue(progress.dropFirst(unconfirmed + 1).contains { $0.isResumeProgressConfirmed })
            assertProgress(progress, total: UInt64(payload.count + fixture.index.count + packageBody.count),
                           cached: UInt64(offset))
        }
    }

    func testFullPartIsVerifiedLocallyAndInvalidContentRangeIsRetriedFromZero() async throws {
        let payload = Data(repeating: 32, count: 20_000_001)
        let body = package.body
        let fixture = try fixture()
        let manifest = try manifest(fixture, image: payload)
        try payload.write(to: fixture.part(payload))
        let origin = try server { request in
            guard request.path.hasPrefix("/cloud.test") else { return .init(body: body) }
            if request.headers["range"] != nil {
                return .init(status: 206, headers: ["Content-Range": "bytes 9-\(payload.count - 1)/\(payload.count + 1)"],
                             body: payload.dropFirst(9))
            }
            return .init(body: payload)
        }
        let downloader = fixture.downloader(origin)
        let result = try await downloader.prepareSystemComponents(manifest) { _ in }
        XCTAssertEqual(try Data(contentsOf: result.debianImage), payload)
        XCTAssertFalse(origin.requests.contains { $0.path.hasPrefix("/cloud.test") })
        try FileManager.default.removeItem(at: result.debianImage)
        try payload.prefix(8).write(to: fixture.part(payload))
        _ = try await downloader.prepareSystemComponents(manifest) { _ in }
        XCTAssertEqual(origin.requests.filter { $0.path.hasPrefix("/cloud.test") }.map { $0.headers["range"] },
                       ["bytes=8-", nil])
    }

    func testLastSourceResumesAfterDisconnectAndVerifiesCombinedBytes() async throws {
        let offset = 1 << 20
        let body = Data(repeating: 71, count: 20_000_001)
        for corrupt in [false, true] {
            let fixture = try fixture()
            let package = Package(name: "large", payload: body)
            let manifest = try manifest(fixture, packages: [package])
            let origin = try server { request in
                if request.path.hasPrefix("/cloud.test") { return .init(body: Self.image) }
                guard request.path.hasPrefix("/snapshot.debian.org") else { return .init(status: 404) }
                if request.headers["range"] == nil {
                    // The response ends early without a declared length. URLSession delivers
                    // the entire prefix before the downloader detects the disconnect.
                    return .shortBody(body.prefix(offset))
                }
                var tail = Data(body.dropFirst(offset))
                if corrupt { tail[0] ^= 1 }
                return .init(status: 206, headers: ["Content-Range": "bytes \(offset)-\(body.count - 1)/\(body.count)"],
                             body: tail)
            }
            do {
                let result = try await fixture.downloader(origin).prepareSystemComponents(manifest) { _ in }
                XCTAssertFalse(corrupt)
                XCTAssertEqual(try Data(contentsOf: XCTUnwrap(result.debPackages[package.filename])), body)
            } catch ComponentDownloader.Failure.sourcesExhausted(let failures) {
                XCTAssertTrue(corrupt)
                XCTAssertEqual(failures.last?.statusOrReason, "SHA-256 校验失败")
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cache(body).path))
                XCTAssertEqual(try Data(contentsOf: fixture.part(body)).count, 0)
            }
            let requests = origin.requests.filter { !$0.path.hasPrefix("/cloud.test") }
            XCTAssertEqual(requests.map { $0.path.split(separator: "/").first.map(String.init) },
                           ["first.test", "second.test", "snapshot.debian.org", "snapshot.debian.org"])
            XCTAssertEqual(requests.map { $0.headers["range"] }, [nil, nil, nil, "bytes=\(offset)-"])
            if requests.count == 4 {
                XCTAssertGreaterThanOrEqual(requests[3].time - requests[2].time, 0.2)
            }
        }
    }

    func testOnlyLastSourceRetriesDisconnectsAndStopsAfterTwoRetries() async throws {
        let fixture = try fixture()
        let manifest = try manifest(fixture)
        let size = package.body.count
        let origin = try server { request in
            if request.path.hasPrefix("/cloud.test") { return .init(body: Self.image) }
            if request.path.hasPrefix("/first.test") { return .init(status: 503) }
            return .init(headers: ["Content-Length": String(size)])
        }
        do {
            _ = try await fixture.downloader(origin).prepareSystemComponents(manifest) { _ in }
            XCTFail("Persistent disconnect should exhaust retries")
        } catch ComponentDownloader.Failure.sourcesExhausted(let failures) {
            XCTAssertEqual(failures.count, 3)
        }
        let hosts = origin.requests.filter { !$0.path.hasPrefix("/cloud.test") }
        XCTAssertEqual(hosts.map { $0.path.split(separator: "/").first.map(String.init) },
                       ["first.test", "second.test", "snapshot.debian.org", "snapshot.debian.org", "snapshot.debian.org"])
    }

    func testCancellationDuringFinalSourceBackoff() async throws {
        let fixture = try fixture()
        let manifest = try manifest(fixture)
        let origin = try server { request in
            if request.path.hasPrefix("/cloud.test") { return .init(body: Self.image) }
            if request.path.hasPrefix("/snapshot.debian.org") { return .init(status: 503, headers: ["Retry-After": "5"]) }
            return .init(status: 404)
        }
        let task = Task { try await fixture.downloader(origin).prepareSystemComponents(manifest) { _ in } }
        try await waitFor { origin.requests.contains { $0.path.hasPrefix("/snapshot.debian.org") } }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancellation was ignored")
        } catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertEqual(origin.requests.filter { $0.path.hasPrefix("/snapshot.debian.org") }.count, 1)
    }

    func testSmallTransferFailureAndStreamingOverflowLeaveNoPartial() async throws {
        let fixture = try fixture()
        let payload = Data(repeating: 12, count: 20_000_000)
        let manifest = try manifest(fixture, image: payload)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let body = package.body
        let origin = try server { request in
            guard request.path.hasPrefix("/cloud.test") else { return .init(body: body) }
            let attempt = attempts.withLock { count in
                count += 1
                return count
            }
            if attempt == 1 {
                return .shortBody(payload.prefix(1 << 20))
            }
            if attempt <= 3 {
                return .init(status: 206, headers: [
                    "Content-Range": "bytes 1048576-19999999/20000000", "Content-Length": String(payload.count - (1 << 20)),
                ])
            }
            if attempt == 4 {
                // Chunked framing allows URLSession to deliver a body larger than the manifest
                // without providing a Content-Length that the downloader could reject first.
                let extra = payload + Data([99])
                let chunk = Data((String(extra.count, radix: 16) + "\r\n").utf8) + extra + Data("\r\n0\r\n\r\n".utf8)
                return .init(headers: ["Transfer-Encoding": "chunked"], body: chunk)
            }
            return .init(body: payload)
        }
        let downloader = fixture.downloader(origin)
        try payload.prefix(512).write(to: fixture.part(payload))
        for attempt in 1...2 {
            do {
                _ = try await downloader.prepareSystemComponents(manifest) { _ in }
                XCTFail("Unverified transfer was accepted")
            } catch ComponentDownloader.Failure.sourcesExhausted(let failures) {
                if attempt == 2 { XCTAssertEqual(failures.first?.statusOrReason, "文件大小不符") }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cache(payload).path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.paths.downloadsPartDir.path), [])
        }
        _ = try await downloader.prepareSystemComponents(manifest) { _ in }
        XCTAssertEqual(origin.requests.filter { $0.path.hasPrefix("/cloud.test") }.map { $0.headers["range"] },
                       [nil, "bytes=1048576-", "bytes=1048576-", nil, nil])
    }

    func testCancellationAndGCProtectActiveSystemAndClaudeFiles() async throws {
        let fixture = try fixture()
        let payload = Data(repeating: 49, count: 20_000_001)
        let manifest = try manifest(fixture, image: payload)
        let retained = try self.manifest(fixture)
        let body = package.body
        let orphan = Data("old orphan payload".utf8)
        try orphan.write(to: fixture.cache(orphan))
        try orphan.write(to: fixture.part(orphan))
        let origin = try server { request in
            if request.path.hasPrefix("/claude.test") {
                return .init(body: Self.compressed, delay: 0.1)
            }
            if request.path.hasPrefix("/cloud.test") {
                return .init(headers: ["Content-Length": String(payload.count)], body: payload.prefix(4 << 20), hold: true)
            }
            return .init(body: body)
        }
        let downloader = fixture.downloader(origin)
        let events = OSAllocatedUnfairLock(initialState: [ComponentDownloadProgress]())
        let system = Task {
            try await downloader.prepareSystemComponents(manifest) { event in events.withLock { $0.append(event) } }
        }
        defer { system.cancel() }
        try await waitFor {
            let size = (try? FileManager.default.attributesOfItem(atPath: fixture.part(payload).path)[.size]) as? Int
            return (size ?? 0) > 0 && FileManager.default.fileExists(atPath: fixture.cache(body).path)
        }
        let claude = try await downloader.prepareClaudeCode(manifest) { _ in }
        XCTAssertEqual(claude, .zst(fixture.cache(Self.compressed)))
        XCTAssertTrue(origin.requests.contains { $0.path.hasPrefix("/claude.test") })
        try await downloader.garbageCollect(retaining: retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.part(payload).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.cache(body).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.cache(Self.compressed).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cache(orphan).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.part(orphan).path))

        system.cancel()
        let count = events.withLock { $0.count }
        do {
            _ = try await system.value
            XCTFail("Cancelled preparation returned a result")
        } catch is CancellationError {}
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(events.withLock { $0.count }, count)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.part(payload).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.cache(body).path))
        try await downloader.garbageCollect(retaining: retained)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.part(payload).path))
    }

    func testConcurrentPreparationsDeduplicateTheSameHash() async throws {
        let fixture = try fixture()
        let manifest = try manifest(fixture, compressed: Self.image)
        let packageBody = package.body
        let origin = try server { request in
            if request.path.hasPrefix("/cloud.test") || request.path.hasPrefix("/claude.test") {
                return .init(body: Self.image, delay: 0.15)
            }
            return .init(body: packageBody)
        }
        // Separate downloader instances share the cache and scheduler.
        async let system = fixture.downloader(origin).prepareSystemComponents(manifest) { _ in }
        async let claude = fixture.downloader(origin).prepareClaudeCode(manifest) { _ in }
        let (systemResult, claudeResult) = try await (system, claude)
        XCTAssertEqual(claudeResult, .zst(systemResult.debianImage))
        XCTAssertEqual(origin.requests.count, 2)
    }

    private func permissions(_ file: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    }
}

private func sha256Hex(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

private final class HTTPOrigin: @unchecked Sendable {
    struct Request: Sendable {
        let path: String
        let headers: [String: String]
        let time: TimeInterval
    }

    struct Response: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var delay: TimeInterval = 0
        var hold = false

        static func shortBody(_ bytes: Data) -> Self {
            let chunk = Data((String(bytes.count, radix: 16) + "\r\n").utf8) + bytes + Data("\r\n0\r\n\r\n".utf8)
            return .init(headers: ["Transfer-Encoding": "chunked"], body: chunk)
        }
    }

    private struct State {
        var requests: [Request] = []
        var active: [Bool: Int] = [:]
        var maximum: [Bool: Int] = [:]
        var connections: [NWConnection] = []
    }

    let url: URL
    private let listener: NWListener
    private let queue = DispatchQueue(label: "cch.component-origin")
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let respond: @Sendable (Request) -> Response
    var requests: [Request] { state.withLock { $0.requests } }

    init(respond: @escaping @Sendable (Request) -> Response) throws {
        self.respond = respond
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state { case .ready, .failed: ready.signal(); default: break }
        }
        let accept = OSAllocatedUnfairLock<(@Sendable (NWConnection) -> Void)?>(initialState: nil)
        listener.newConnectionHandler = { connection in
            let handler = accept.withLock { $0 }
            handler?(connection)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port else {
            listener.cancel()
            throw URLError(.cannotConnectToHost)
        }
        url = URL(string: "http://127.0.0.1:\(port.rawValue)")!
        accept.withLock { $0 = { [weak self] connection in self?.accept(connection) } }
    }

    func stop() {
        listener.cancel()
        state.withLock { state in
            for connection in state.connections { connection.cancel() }
            state.connections.removeAll()
        }
    }

    func maxConcurrent(snapshot: Bool) -> Int { state.withLock { $0.maximum[snapshot, default: 0] } }

    private func accept(_ connection: NWConnection) {
        state.withLock { $0.connections.append(connection) }
        connection.start(queue: queue)
        read(connection, buffered: Data())
    }

    private func read(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, done, error in
            guard let self else { return }
            var bytes = buffered
            if let data { bytes.append(data) }
            if let end = bytes.range(of: Data("\r\n\r\n".utf8)) {
                self.reply(connection, header: String(decoding: bytes[..<end.lowerBound], as: UTF8.self))
            } else if !done, error == nil {
                self.read(connection, buffered: bytes)
            }
        }
    }

    private func reply(_ connection: NWConnection, header: String) {
        let lines = header.components(separatedBy: "\r\n")
        let path = lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? ""
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2 { headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces) }
        }
        let request = Request(path: path, headers: headers, time: ProcessInfo.processInfo.systemUptime)
        let snapshot = path.hasPrefix("/snapshot.debian.org")
        state.withLock { state in
            state.requests.append(request)
            state.active[snapshot, default: 0] += 1
            state.maximum[snapshot] = max(state.maximum[snapshot, default: 0], state.active[snapshot, default: 0])
        }
        let response = respond(request)
        var wire = "HTTP/1.1 \(response.status) Fixture\r\nConnection: close\r\n"
        var responseHeaders = response.headers
        if responseHeaders["Content-Length"] == nil, responseHeaders["Transfer-Encoding"] == nil {
            responseHeaders["Content-Length"] = String(response.body.count)
        }
        for (key, value) in responseHeaders { wire += "\(key): \(value)\r\n" }
        wire += "\r\n"
        let payload = Data(wire.utf8) + response.body
        queue.asyncAfter(deadline: .now() + response.delay) { [weak self] in
            self?.state.withLock { $0.active[snapshot, default: 0] -= 1 }
            connection.send(content: payload, completion: .contentProcessed { _ in
                if !response.hold {
                    connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
                }
            })
        }
    }
}
#endif

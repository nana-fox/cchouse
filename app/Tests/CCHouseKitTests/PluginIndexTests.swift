import CCHCore
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import XCTest
@testable import CCHouseKit

final class PluginIndexTests: XCTestCase {
    private static let fixedNow = Date(timeIntervalSince1970: 1796126400) // 2026-12-01T12:00:00Z
    private static let issued = "2026-12-01T00:00:00Z"
    private static let expires = "2026-12-02T00:00:00Z"
    private static let archiveDigest = String(repeating: "a", count: 64)
    private static let iconDigest = String(repeating: "b", count: 64)
    private static let archiveURL = "https://cchouse.app/plugins/magpie.tar.gz"
    private let signingKey = Curve25519.Signing.PrivateKey()
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            while let child = enumerator?.nextObject() as? URL {
                if (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    _ = chmod(child.path, 0o700)
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
        StubProtocol.set(nil)
    }

    func testV2PluginIndexWithAndWithoutIcon() throws {
        let icon = IndexIconRef(url: "https://cchouse.app/plugins/icons/\(Self.iconDigest).png",
                                sha256: Self.iconDigest, size: 7349)
        let withIcon = try PluginIndex.verify(
            try signedIndex(version: 2, domainVersion: 2, serial: 3, icon: icon),
            keys: [signingKey.publicKey], now: Self.fixedNow
        )
        XCTAssertEqual(withIcon.version, 2)
        XCTAssertEqual(withIcon.serial, 3)
        XCTAssertEqual(withIcon.plugins.first?.icon, icon)

        let withoutIcon = try PluginIndex.verify(
            try signedIndex(version: 2, domainVersion: 2, serial: 3, icon: nil),
            keys: [signingKey.publicKey], now: Self.fixedNow
        )
        XCTAssertEqual(withoutIcon.version, 2)
        XCTAssertNil(withoutIcon.plugins.first?.icon)
    }

    func testCrossDomainSignaturesAndV1IconRejected() throws {
        let icon = IndexIconRef(url: "https://cchouse.app/plugins/icons/\(Self.iconDigest).png",
                                sha256: Self.iconDigest, size: 128)
        let v2SignedAsV1 = try signedIndex(version: 2, domainVersion: 1, serial: 3, icon: icon)
        XCTAssertThrowsError(try PluginIndex.verify(v2SignedAsV1, keys: [signingKey.publicKey], now: Self.fixedNow)) {
            XCTAssertEqual($0 as? PluginStoreError, .pluginInvalid)
        }

        let v1SignedAsV2 = try signedIndex(version: 1, domainVersion: 2, serial: 3, icon: nil)
        XCTAssertThrowsError(try PluginIndex.verify(v1SignedAsV2, keys: [signingKey.publicKey], now: Self.fixedNow)) {
            XCTAssertEqual($0 as? PluginStoreError, .pluginInvalid)
        }

        let v1WithIcon = try signedIndex(version: 1, domainVersion: 1, serial: 3, icon: icon)
        XCTAssertThrowsError(try PluginIndex.verify(v1WithIcon, keys: [signingKey.publicKey], now: Self.fixedNow)) {
            XCTAssertEqual($0 as? PluginStoreError, .pluginInvalid)
        }
    }

    func testV2PluginIconRejectsAppCategoryAndMalformedRefs() throws {
        let d = Self.iconDigest
        let other = String(repeating: "c", count: 64)
        let badRefs: [(String, String)] = [
            ("apps category", #"{"url":"https://cchouse.app/apps/icons/\#(d).png","sha256":"\#(d)","size":100}"#),
            ("http", #"{"url":"http://cchouse.app/plugins/icons/\#(d).png","sha256":"\#(d)","size":100}"#),
            ("wrong host", #"{"url":"https://evil.example/plugins/icons/\#(d).png","sha256":"\#(d)","size":100}"#),
            ("digest mismatch", #"{"url":"https://cchouse.app/plugins/icons/\#(other).png","sha256":"\#(d)","size":100}"#),
            ("zero size", #"{"url":"https://cchouse.app/plugins/icons/\#(d).png","sha256":"\#(d)","size":0}"#),
            ("oversized", #"{"url":"https://cchouse.app/plugins/icons/\#(d).png","sha256":"\#(d)","size":65537}"#),
            ("extra key", #"{"url":"https://cchouse.app/plugins/icons/\#(d).png","sha256":"\#(d)","size":100,"x":1}"#),
        ]
        for (label, rawIcon) in badRefs {
            let env = try signedIndex(version: 2, domainVersion: 2, serial: 3, rawIconJSON: rawIcon)
            XCTAssertThrowsError(try PluginIndex.verify(env, keys: [signingKey.publicKey], now: Self.fixedNow), label) {
                XCTAssertEqual($0 as? PluginStoreError, .pluginInvalid)
            }
        }
    }

    func testFetchOfficialIndexPrefersV2FallsBackToV1AndPersistsAcrossRestart() async throws {
        let paths = try makeRoot()
        let store = PluginArtifactStore(paths: paths, keys: [signingKey.publicKey],
                                        https: PluginHTTPS(testProtocol: StubProtocol.self),
                                        now: { Self.fixedNow })
        let icon = IndexIconRef(url: "https://cchouse.app/plugins/icons/\(Self.iconDigest).png",
                                sha256: Self.iconDigest, size: 512)
        let v1s3 = try signedIndex(version: 1, domainVersion: 1, serial: 3, icon: nil)
        let v2s3 = try signedIndex(version: 2, domainVersion: 2, serial: 3, icon: icon)

        // 1. v2 returns 404 -> transparent fallback to v1.
        let requested = OSAllocatedUnfairLock(initialState: [URL]())
        StubProtocol.set { request in
            if let url = request.url { requested.withLock { $0.append(url) } }
            if request.url == PluginIndex.officialV2URL { return (404, Data()) }
            if request.url == PluginIndex.officialURL { return (200, v1s3) }
            return (404, Data())
        }
        let first = try await store.fetchOfficialIndex()
        XCTAssertEqual(first.version, 1)
        XCTAssertEqual(first.serial, 3)
        XCTAssertEqual(requested.withLock { $0 }, [PluginIndex.officialV2URL, PluginIndex.officialURL])
        XCTAssertEqual(try store.acceptedIndex().serial, 3)
        XCTAssertEqual(try store.acceptedIndex().version, 1)

        // 2. Now v2 is deployed at the SAME serial=3 -> one-way v1 -> v2 upgrade succeeds & persists!
        requested.withLock { $0.removeAll() }
        StubProtocol.set { request in
            if let url = request.url { requested.withLock { $0.append(url) } }
            if request.url == PluginIndex.officialV2URL { return (200, v2s3) }
            return (500, Data())
        }
        let upgraded = try await store.fetchOfficialIndex()
        XCTAssertEqual(upgraded.version, 2)
        XCTAssertEqual(upgraded.serial, 3)
        XCTAssertEqual(upgraded.plugins.first?.icon, icon)
        XCTAssertEqual(requested.withLock { $0 }, [PluginIndex.officialV2URL])

        // 3. Offline restart reads persisted v2 index cleanly.
        let reloaded = try PluginArtifactStore(paths: paths, keys: [signingKey.publicKey],
                                               now: { Self.fixedNow }).acceptedIndex()
        XCTAssertEqual(reloaded.version, 2)
        XCTAssertEqual(reloaded.plugins.first?.icon, icon)

        // 4. Downgrade back to v1 serial=3 or rolled-back v2 serial=2 is rejected as rollback.
        do {
            _ = try await store.acceptSignedIndex(v1s3)
            XCTFail("Expected rollback when downgrading v2 serial=3 to v1 serial=3")
        } catch {
            XCTAssertEqual(error as? PluginStoreError, .indexRollback)
        }
        let v2s2 = try signedIndex(version: 2, domainVersion: 2, serial: 2, icon: icon)
        StubProtocol.set { request in
            if request.url == PluginIndex.officialV2URL { return (200, v2s2) }
            return (200, v1s3)
        }
        do {
            _ = try await store.fetchOfficialIndex()
            XCTFail("Expected rollback without falling back to v1")
        } catch {
            XCTAssertEqual(error as? PluginStoreError, .indexRollback)
        }

        // 5. Higher serial v1 (serial=4) is still accepted if v2 is unavailable.
        let v1s4 = try signedIndex(version: 1, domainVersion: 1, serial: 4, icon: nil)
        StubProtocol.set { request in
            if request.url == PluginIndex.officialV2URL { return (404, Data()) }
            if request.url == PluginIndex.officialURL { return (200, v1s4) }
            return (404, Data())
        }
        let next = try await store.fetchOfficialIndex()
        XCTAssertEqual(next.version, 1)
        XCTAssertEqual(next.serial, 4)
    }

    /// XR-1: After accepting v2 at serial S, a v2 transport failure that falls back to same-serial v1
    /// must surface the original v2 network error rather than misleading `.indexRollback`.
    func testV2TransportErrorWithSameSerialV1FallbackSurfacesOriginalNetworkError() async throws {
        let paths = try makeRoot()
        let clock = OSAllocatedUnfairLock(initialState: Self.fixedNow)
        let store = PluginArtifactStore(paths: paths, keys: [signingKey.publicKey],
                                        https: PluginHTTPS(testProtocol: StubProtocol.self),
                                        now: { clock.withLock { $0 } },
                                        downloadRetryDelays: [.zero])
        let icon = IndexIconRef(url: "https://cchouse.app/plugins/icons/\(String(repeating: "a", count: 64)).png",
                                sha256: String(repeating: "a", count: 64), size: 128)
        let v2s4 = try signedIndex(version: 2, domainVersion: 2, serial: 4, icon: icon, expiresAt: "2026-12-11T00:00:00Z")
        let v1s4 = try signedIndex(version: 1, domainVersion: 1, serial: 4, icon: nil, expiresAt: "2026-12-15T00:00:00Z")
        let v1s3 = try signedIndex(version: 1, domainVersion: 1, serial: 3, icon: nil, expiresAt: "2026-12-15T00:00:00Z")
        _ = try await store.acceptSignedIndex(v2s4)

        StubProtocol.set { request in
            if request.url == PluginIndex.officialV2URL { throw URLError(.networkConnectionLost) }
            if request.url == PluginIndex.officialURL { return (200, v1s4) }
            return (404, Data())
        }
        do {
            _ = try await store.fetchOfficialIndex()
            XCTFail("Expected original v2 transport error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost, "Expected v2 URLError, got \(error)")
        }

        // Still surfaces v2 transport error even after cached v2 expires.
        clock.withLock { $0 = PluginIndex.date("2026-12-12T00:00:00Z")! }
        do {
            _ = try await store.fetchOfficialIndex()
            XCTFail("Expected original v2 transport error after expiry")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost, "Expected v2 URLError, got \(error)")
        }

        // Genuine lower-serial rollback still reports `.indexRollback`.
        StubProtocol.set { request in
            if request.url == PluginIndex.officialV2URL { throw URLError(.networkConnectionLost) }
            if request.url == PluginIndex.officialURL { return (200, v1s3) }
            return (404, Data())
        }
        do {
            _ = try await store.fetchOfficialIndex()
            XCTFail("Expected indexRollback for lower serial")
        } catch {
            XCTAssertEqual(error as? PluginStoreError, .indexRollback)
        }
    }

    @MainActor
    func testStartupBackgroundRefreshFetchesIndexAndCachesIconForInstalledPluginMissingArtifactIcon() async throws {
        let paths = try makeRoot()
        let iconPNG = try makePNG(width: 64, height: 64)
        let iconDigest = PluginTreeDigest.hex(SHA256.hash(data: iconPNG))
        let iconRef = IndexIconRef(url: "https://cchouse.app/plugins/icons/\(iconDigest).png",
                                   sha256: iconDigest, size: Int64(iconPNG.count))
        let v2 = try signedIndex(version: 2, domainVersion: 2, serial: 5, icon: iconRef)

        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }

        let requests = OSAllocatedUnfairLock(initialState: [URL]())
        StubProtocol.set { request in
            if let url = request.url { requests.withLock { $0.append(url) } }
            if request.url == PluginIndex.officialV2URL { return (200, v2) }
            if request.url?.absoluteString == iconRef.url { return (200, iconPNG) }
            return (404, Data())
        }
        let store = PluginArtifactStore(paths: paths, keys: [signingKey.publicKey],
                                        https: PluginHTTPS(testProtocol: StubProtocol.self),
                                        now: { Self.fixedNow })

        // 1. No plugins installed -> no-op, zero network requests.
        model.store.pluginLibrary = PluginLibrary()
        let emptyManager = PluginManager(model: model, artifacts: store)
        XCTAssertFalse(emptyManager.shouldCheckStartupIndexRefresh())
        XCTAssertNil(emptyManager.startupIndexRefreshTask)
        XCTAssertTrue(requests.withLock { $0.isEmpty })

        // 2. Installed plugin missing artifact icon.png and missing index.json -> background refresh + icon cache.
        //    Works for both official and locally installed plugins whose ID appears in index-v2.
        let entry = try makeLibraryEntry(id: "magpie", name: "Magpie", sha256: Self.archiveDigest)
        var library = PluginLibrary()
        library.plugins = [entry]
        model.store.pluginLibrary = library

        let manager = PluginManager(model: model, artifacts: store)
        let refreshTask = try XCTUnwrap(manager.startupIndexRefreshTask)
        await refreshTask.value
        await manager.iconPrefetchTask?.value

        XCTAssertEqual(manager.cachedIndex?.version, 2)
        XCTAssertEqual(manager.indexIcon(for: "magpie"), iconRef)
        let cachedFile = paths.pluginIconsDir.appendingPathComponent("\(iconDigest).png")
        XCTAssertEqual(try Data(contentsOf: cachedFile), iconPNG)
        XCTAssertTrue(requests.withLock { $0.contains(PluginIndex.officialV2URL) })
        XCTAssertTrue(requests.withLock { $0.contains(where: { $0.absoluteString == iconRef.url }) })
        XCTAssertNil(model.dialog)

        // 3. Subsequent startup with valid cached v2 index -> zero network requests.
        requests.withLock { $0.removeAll() }
        let warmManager = PluginManager(model: model, artifacts: store)
        XCTAssertFalse(warmManager.shouldCheckStartupIndexRefresh())
        XCTAssertNil(warmManager.startupIndexRefreshTask)
        await warmManager.iconPrefetchTask?.value
        XCTAssertTrue(requests.withLock { $0.isEmpty })

        // 3b. Fresh non-expired index without an icon ref for an installed or local plugin -> 0 network fetches on startup.
        let freshNoIconRoot = try makeRoot()
        let freshNoIconStore = PluginArtifactStore(paths: freshNoIconRoot, keys: [signingKey.publicKey],
                                                   https: PluginHTTPS(testProtocol: StubProtocol.self),
                                                   now: { Self.fixedNow })
        _ = try await freshNoIconStore.acceptSignedIndex(try signedIndex(version: 2, domainVersion: 2, serial: 6, icon: nil))
        let freshNoIconModel = try AppModel(paths: freshNoIconRoot, secrets: MemorySecretStore())
        defer { freshNoIconModel.shutdownControl() }
        let localEntry = try makeLibraryEntry(id: "local-dev", name: "Local Dev", sha256: Self.archiveDigest, source: "local")
        var freshLib = PluginLibrary()
        freshLib.plugins = [entry, localEntry]
        freshNoIconModel.store.pluginLibrary = freshLib
        requests.withLock { $0.removeAll() }
        let freshNoIconManager = PluginManager(model: freshNoIconModel, artifacts: freshNoIconStore)
        XCTAssertFalse(freshNoIconManager.shouldCheckStartupIndexRefresh())
        XCTAssertNil(freshNoIconManager.startupIndexRefreshTask)
        XCTAssertTrue(requests.withLock { $0.isEmpty })

        // 3c. Locally installed plugin with an official ID ("magpie") when cachedIndex is missing -> fetches once & caches icon.
        let localRoot = try makeRoot()
        let localStore = PluginArtifactStore(paths: localRoot, keys: [signingKey.publicKey],
                                             https: PluginHTTPS(testProtocol: StubProtocol.self),
                                             now: { Self.fixedNow })
        let localModel = try AppModel(paths: localRoot, secrets: MemorySecretStore())
        defer { localModel.shutdownControl() }
        var localMagpieLib = PluginLibrary()
        localMagpieLib.plugins = [try makeLibraryEntry(id: "magpie", name: "Magpie", sha256: Self.archiveDigest, source: "local")]
        localModel.store.pluginLibrary = localMagpieLib
        requests.withLock { $0.removeAll() }
        let localMagpieManager = PluginManager(model: localModel, artifacts: localStore)
        let localRefresh = try XCTUnwrap(localMagpieManager.startupIndexRefreshTask)
        await localRefresh.value
        await localMagpieManager.iconPrefetchTask?.value
        XCTAssertEqual(localMagpieManager.indexIcon(for: "magpie"), iconRef)
        XCTAssertTrue(requests.withLock { $0.contains(PluginIndex.officialV2URL) })

        // 4. Installed official plugin WITH sealed artifact icon.png -> background check finds icon.png and makes zero network requests.
        let sealedRoot = try makeRoot()
        let sealedModel = try AppModel(paths: sealedRoot, secrets: MemorySecretStore())
        defer { sealedModel.shutdownControl() }
        let sealedArtifact = try XCTUnwrap(sealedRoot.pluginArtifact(Self.archiveDigest))
        try FileManager.default.createDirectory(at: sealedArtifact, withIntermediateDirectories: true)
        let artifactIcon = sealedArtifact.appendingPathComponent("icon.png")
        try iconPNG.write(to: artifactIcon)
        for (url, mode) in [(sealedRoot.pluginsDir, 0o700), (sealedRoot.pluginSHA256Dir, 0o755),
                            (artifactIcon, 0o444), (sealedArtifact, 0o555)] {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        var sealedLib = PluginLibrary()
        sealedLib.plugins = [entry]
        sealedModel.store.pluginLibrary = sealedLib
        let sealedStore = PluginArtifactStore(paths: sealedRoot, keys: [signingKey.publicKey],
                                              https: PluginHTTPS(testProtocol: StubProtocol.self),
                                              now: { Self.fixedNow })
        requests.withLock { $0.removeAll() }
        let sealedManager = PluginManager(model: sealedModel, artifacts: sealedStore)
        await sealedManager.startupIndexRefreshTask?.value
        XCTAssertNil(sealedManager.cachedIndex)
        XCTAssertTrue(requests.withLock { $0.isEmpty })
    }

    @MainActor
    func testStartupBackgroundRefreshStaysSilentWhenOffline() async throws {
        let paths = try makeRoot()
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }

        let entry = try makeLibraryEntry(id: "magpie", name: "Magpie", sha256: Self.archiveDigest)
        var library = PluginLibrary()
        library.plugins = [entry]
        model.store.pluginLibrary = library

        // Unset StubProtocol handler so requests fail with URLError(.cannotConnectToHost).
        StubProtocol.set(nil)
        let store = PluginArtifactStore(paths: paths, keys: [signingKey.publicKey],
                                        https: PluginHTTPS(testProtocol: StubProtocol.self),
                                        now: { Self.fixedNow })
        let manager = PluginManager(model: model, artifacts: store)
        let task = try XCTUnwrap(manager.startupIndexRefreshTask)
        await task.value

        XCTAssertNil(manager.cachedIndex)
        XCTAssertNil(model.dialog, "Offline startup icon refresh must never show an error alert")
    }

    private func makeLibraryEntry(id: String, name: String, sha256: String, source: String = "official") throws -> PluginLibrary.Entry {
        let raw = Data("""
        {"id":"\(id)","version":"0.1.0","name":"\(name)","sha256":"\(sha256)","tree_sha256":"\(String(repeating: "c", count: 64))","entry":"bin/\(id)","source":"\(source)","state":"installed","installed_at":"\(Self.issued)"}
        """.utf8)
        return try JSONDecoder().decode(PluginLibrary.Entry.self, from: raw)
    }

    private func makePNG(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.25, green: 0.45, blue: 0.75, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        return data as Data
    }

    private func makeRoot() throws -> CCHPaths {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("cch-pidx-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try DataLayout.prepare(root)
        roots.append(root)
        return CCHPaths(root: root)
    }

    private func signedIndex(version: Int, domainVersion: Int, serial: UInt64,
                             icon: IndexIconRef? = nil, rawIconJSON: String? = nil,
                             expiresAt: String? = nil) throws -> Data {
        let iconFragment: String
        if let rawIconJSON {
            iconFragment = #","icon":\#(rawIconJSON)"#
        } else if let icon {
            iconFragment = #","icon":{"url":"\#(icon.url)","sha256":"\#(icon.sha256)","size":\#(icon.size)}"#
        } else {
            iconFragment = ""
        }
        let raw = Data("""
        {"format":"cchouse-plugin-index","version":\(version),"serial":\(serial),"issued_at":"\(Self.issued)","expires_at":"\(expiresAt ?? Self.expires)","plugins":[{"id":"magpie","name":"Magpie","version":"0.1.0","sha256":"\(Self.archiveDigest)","size":1024,"url":"\(Self.archiveURL)"\(iconFragment)}]}
        """.utf8)
        let domain = "cchouse-plugin-index-v\(domainVersion)\0"
        let sig = try signingKey.signature(for: Data(domain.utf8) + raw)
        let keyID = String(PluginTreeDigest.hex(SHA256.hash(data: signingKey.publicKey.rawRepresentation)).prefix(16))
        return Data("""
        {"payload":"\(DesktopAppRules.base64URL(raw))","signatures":[{"key_id":"\(keyID)","sig":"\(DesktopAppRules.base64URL(sig))"}]}
        """.utf8)
    }

    private final class StubProtocol: URLProtocol {
        private static let handler = OSAllocatedUnfairLock<(@Sendable (URLRequest) throws -> (Int, Data))?>(initialState: nil)

        static func set(_ block: (@Sendable (URLRequest) throws -> (Int, Data))?) {
            handler.withLock { $0 = block }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let block = Self.handler.withLock({ $0 }), let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            do {
                let (status, body) = try block(request)
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Length": "\(body.count)"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }
}

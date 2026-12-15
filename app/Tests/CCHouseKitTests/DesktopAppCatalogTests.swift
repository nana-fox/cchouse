import AppKit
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

@MainActor
final class DesktopAppCatalogTests: XCTestCase {
    nonisolated private static let now = DesktopAppRules.date("2026-12-10T12:00:00Z")!
    private static let diskA = String(repeating: "a", count: 64)
    private static let diskB = String(repeating: "b", count: 64)
    private static let diskC = String(repeating: "c", count: 64)
    private static let diskD = String(repeating: "d", count: 64)
    private static let artifact = Data("shared deb payload\n".utf8)
    private static let pkgDigest = DesktopAppRules.digest(artifact)
    private static let pkgURL = "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/example.deb"
    private let signer = Curve25519.Signing.PrivateKey()
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            while let child = entries?.nextObject() as? URL {
                if (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    _ = chmod(child.path, 0o700)
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
        Origin.set(nil)
    }

    func testRefreshAndRefreshBeforeOpenAllowSlowResponsesBeyondThreeSeconds() async throws {
        let paths = try makeRoot()
        let catalog = DesktopAppCatalog(paths: paths)
        await catalog.startupSweep?.value
        XCTAssertGreaterThanOrEqual(catalog.refreshTimeout, .seconds(15))
        XCTAssertGreaterThanOrEqual(catalog.openRefreshTimeout, .seconds(15))
        catalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now },
            downloadRetryDelays: [.zero]
        )
        let envelope = try signedIndex(serial: 3, diskIDs: [Self.diskA, Self.diskB])
        let calls = OSAllocatedUnfairLock(initialState: 0)
        Origin.set { _ in
            calls.withLock { $0 += 1 }
            // Exceeds the old 3-second deadline, well within the relaxed 15-20s deadline.
            Thread.sleep(forTimeInterval: 3.3)
            return (200, [:], envelope)
        }

        await catalog.refreshBeforeOpen()
        XCTAssertEqual(catalog.index?.serial, 3, "refreshBeforeOpen should succeed when response takes >3s")
        XCTAssertEqual(calls.withLock { $0 }, 1)
    }

    func testAutoRefreshTriggersOnMissingDiskIDAndExpiredIndexAndRespectsCooldown() async throws {
        let paths = try makeRoot()
        let catalog = DesktopAppCatalog(paths: paths)
        await catalog.startupSweep?.value
        let clock = OSAllocatedUnfairLock(initialState: Self.now)
        catalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { clock.withLock { $0 } },
            downloadRetryDelays: [.zero]
        )
        catalog.backgroundRefreshCooldown = .seconds(60)

        let env1 = try signedIndex(serial: 1, diskIDs: [Self.diskA], expiresAt: "2026-12-11T00:00:00Z")
        let env2 = try signedIndex(serial: 2, diskIDs: [Self.diskA, Self.diskB], expiresAt: "2026-12-12T00:00:00Z")
        let env3 = try signedIndex(serial: 3, diskIDs: [Self.diskA, Self.diskB, Self.diskD], expiresAt: "2026-12-13T00:00:00Z")

        let currentEnvelope = OSAllocatedUnfairLock(initialState: env1)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        Origin.set { _ in
            calls.withLock { $0 += 1 }
            return (200, [:], currentEnvelope.withLock { $0 })
        }

        // Seed disk cache with serial=1 (only diskA). Loaded-from-disk index needs online check once.
        _ = try catalog.artifacts.accept(env1)
        catalog.reload()
        XCTAssertTrue(catalog.needsRefresh(forDiskIDs: [Self.diskA]))

        await catalog.refreshInBackgroundIfNeeded(forDiskIDs: [Self.diskA])?.value
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertFalse(catalog.needsRefresh(forDiskIDs: [Self.diskA]))

        // Requesting diskB (missing from serial=1) triggers immediate refresh even within cooldown.
        currentEnvelope.withLock { $0 = env2 }
        XCTAssertTrue(catalog.needsRefresh(forDiskIDs: [Self.diskB]))
        await catalog.refreshInBackgroundIfNeeded(forDiskIDs: [Self.diskB])?.value
        XCTAssertEqual(calls.withLock { $0 }, 2)
        XCTAssertEqual(catalog.index?.serial, 2)
        XCTAssertTrue(catalog.supportsDiskID(Self.diskB))

        // Requesting diskC (still absent on server) triggers 1 attempt, then cooldown suppresses hammering.
        await catalog.refreshInBackgroundIfNeeded(forDiskIDs: [Self.diskC])?.value
        XCTAssertEqual(calls.withLock { $0 }, 3)
        XCTAssertNil(catalog.refreshInBackgroundIfNeeded(forDiskIDs: [Self.diskC]),
                     "Repeated checks for the same missing disk_id must respect cooldown")
        XCTAssertEqual(calls.withLock { $0 }, 3)

        // Introducing a brand-new missing diskD bypasses cooldown and refreshes immediately.
        currentEnvelope.withLock { $0 = env3 }
        await catalog.refreshInBackgroundIfNeeded(forDiskIDs: [Self.diskC, Self.diskD])?.value
        XCTAssertEqual(calls.withLock { $0 }, 4)
        XCTAssertEqual(catalog.index?.serial, 3)
        XCTAssertTrue(catalog.supportsDiskID(Self.diskD))

        // Advancing time past expiresAt marks index stale/expired and triggers refresh once cooldown allows.
        clock.withLock { $0 = DesktopAppRules.date("2026-12-13T01:00:00Z")! }
        XCTAssertTrue(catalog.needsRefresh(forDiskIDs: [Self.diskA]))
    }

    func testConcurrentBackgroundRefreshesCoalesceIntoSingleRequest() async throws {
        let paths = try makeRoot()
        let catalog = DesktopAppCatalog(paths: paths)
        await catalog.startupSweep?.value
        catalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now },
            downloadRetryDelays: [.zero]
        )
        let envelope = try signedIndex(serial: 2, diskIDs: [Self.diskA])
        let calls = OSAllocatedUnfairLock(initialState: 0)
        Origin.set { _ in
            calls.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.15)
            return (200, [:], envelope)
        }

        let t1 = catalog.refreshInBackgroundIfNeeded(forDiskIDs: [Self.diskA])
        let t2 = catalog.refreshInBackgroundIfNeeded(forDiskIDs: [Self.diskA])
        let t3 = catalog.refreshInBackgroundIfNeeded(forDiskIDs: [Self.diskB])
        await t1?.value
        await t2?.value
        await t3?.value
        XCTAssertEqual(calls.withLock { $0 }, 1, "Concurrent background refreshes must coalesce into one request")
        XCTAssertEqual(catalog.index?.serial, 2)
    }

    func testRefreshBeforeOpenRefreshesWhenRequestedDiskIDIsMissingEvenWithin24Hours() async throws {
        let paths = try makeRoot()
        let catalog = DesktopAppCatalog(paths: paths)
        await catalog.startupSweep?.value
        catalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now },
            downloadRetryDelays: [.zero]
        )
        let env1 = try signedIndex(serial: 1, diskIDs: [Self.diskA])
        let env2 = try signedIndex(serial: 2, diskIDs: [Self.diskA, Self.diskB])
        let currentEnvelope = OSAllocatedUnfairLock(initialState: env1)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        Origin.set { _ in
            calls.withLock { $0 += 1 }
            return (200, [:], currentEnvelope.withLock { $0 })
        }

        _ = try await catalog.refresh()
        XCTAssertEqual(calls.withLock { $0 }, 1)

        // Covered diskA within 24h: skips network.
        await catalog.refreshBeforeOpen(forDiskID: Self.diskA)
        XCTAssertEqual(calls.withLock { $0 }, 1)

        // Missing diskB: refreshes immediately even within 24h.
        currentEnvelope.withLock { $0 = env2 }
        await catalog.refreshBeforeOpen(forDiskID: Self.diskB)
        XCTAssertEqual(calls.withLock { $0 }, 2)
        XCTAssertEqual(catalog.index?.serial, 2)
        XCTAssertTrue(catalog.supportsDiskID(Self.diskB))
    }

    func testCacheAutomaticallyReclaimsUnreferencedOldBundleAfterSwitchingVariant() async throws {
        let paths = try makeRoot()
        let accountStore = AccountStore(paths: paths, secrets: MemorySecretStore())
        let acctID = try XCTUnwrap(AccountID("switcher"))
        let savedConfig = try accountStore.save(AccountConfig(
            id: acctID, displayName: "Switcher", macAddress: "02:11:22:33:44:55",
            cpus: 2, memoryMiB: 4096, network: .offline, proxy: nil,
            machineIdB64: "AAAA", baseDiskID: Self.diskA
        ))
        let diskURL = paths.disk(acctID)
        try Data(count: 4096).write(to: diskURL)
        try DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: diskURL), neverAdmitted: false)
            .write(in: paths.accountDir(acctID), root: paths.root)

        let catalog = DesktopAppCatalog(paths: paths)
        await catalog.startupSweep?.value
        catalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now },
            downloadRetryDelays: [.zero]
        )

        let mA = try manifestData(baseDiskID: Self.diskA)
        let mB = try manifestData(baseDiskID: Self.diskB)
        let dA = DesktopAppRules.digest(mA)
        let dB = DesktopAppRules.digest(mB)
        let env = try signedIndex(serial: 1, diskIDs: [Self.diskA, Self.diskB])
        let accepted = try catalog.artifacts.accept(env)
        catalog.reload()

        let debCalls = OSAllocatedUnfairLock(initialState: 0)
        Origin.set { request in
            if request.url?.lastPathComponent == dA + ".json" { return (200, [:], mA) }
            if request.url?.lastPathComponent == dB + ".json" { return (200, [:], mB) }
            debCalls.withLock { $0 += 1 }
            return (200, [:], Self.artifact)
        }

        let selA = try catalog.artifacts.selection(index: accepted, baseDiskID: Self.diskA, hostVersion: "0.1.33")
        try await catalog.cache(selA)
        XCTAssertEqual(debCalls.withLock { $0 }, 1)
        XCTAssertEqual(catalog.library?.entries.first?.bundles.map(\.digest), [dA])

        // Upgrade the account's config to diskB (as an in-place system upgrade updates effectiveBaseDiskID), then cache variant B.
        var upgradedConfig = savedConfig
        upgradedConfig.effectiveBaseDiskID = Self.diskB
        try FileOps.writeAtomically(upgradedConfig.encoded(), to: paths.configFile(acctID), mode: 0o600)
        let selB = try catalog.artifacts.selection(index: accepted, baseDiskID: Self.diskB, hostVersion: "0.1.33")
        try await catalog.cache(selB)

        // Shared .deb was reused (0 extra .deb requests) AND orphan bundle A was automatically reclaimed!
        XCTAssertEqual(debCalls.withLock { $0 }, 1)
        XCTAssertEqual(catalog.library?.entries.first?.bundles.map(\.digest), [dB])
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.appSHA256Dir.appendingPathComponent(dA).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.appSHA256Dir.appendingPathComponent(dB).path))
    }

    func testRefreshPrefersV2FallsBackToV1UpgradesSameSerialAndPrefetchesVerifiedIcon() async throws {
        let paths = try makeRoot()
        let iconPNG = try makePNG(width: 48, height: 48)
        let iconDigest = DesktopAppRules.digest(iconPNG)
        let iconRef = IndexIconRef(url: "https://cchouse.app/apps/icons/\(iconDigest).png",
                                   sha256: iconDigest, size: Int64(iconPNG.count))

        let v1s4 = try signedIndex(serial: 4, diskIDs: [Self.diskA], version: 1, icon: nil)
        let v2s4 = try signedIndex(serial: 4, diskIDs: [Self.diskA], version: 2, icon: iconRef)

        let catalog = DesktopAppCatalog(paths: paths)
        await catalog.startupSweep?.value
        catalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now },
            downloadRetryDelays: [.zero]
        )

        // 1. v2 returns 404 -> transparent fallback to v1 serial=4.
        let requestedURLs = OSAllocatedUnfairLock(initialState: [URL]())
        Origin.set { request in
            if let url = request.url { requestedURLs.withLock { $0.append(url) } }
            if request.url == DesktopAppIndex.officialV2URL { return (404, [:], Data()) }
            if request.url == DesktopAppIndex.officialURL { return (200, [:], v1s4) }
            return (404, [:], Data())
        }
        let v1 = try await catalog.refresh()
        XCTAssertEqual(v1.version, 1)
        XCTAssertEqual(v1.serial, 4)
        XCTAssertNil(v1.apps.first?.icon)
        XCTAssertEqual(requestedURLs.withLock { $0 }, [DesktopAppIndex.officialV2URL, DesktopAppIndex.officialURL])

        // 2. v2 becomes live at the SAME serial=4 -> seamless one-way upgrade + verified icon prefetch!
        requestedURLs.withLock { $0.removeAll() }
        Origin.set { request in
            if let url = request.url { requestedURLs.withLock { $0.append(url) } }
            if request.url == DesktopAppIndex.officialV2URL { return (200, [:], v2s4) }
            if request.url?.absoluteString == iconRef.url { return (200, [:], iconPNG) }
            return (404, [:], Data())
        }
        let v2 = try await catalog.refresh()
        XCTAssertEqual(v2.version, 2)
        XCTAssertEqual(v2.serial, 4)
        XCTAssertEqual(v2.apps.first?.icon, iconRef)
        await catalog.iconPrefetchTask?.value

        let cachedIconFile = paths.appIconsDir.appendingPathComponent("\(iconDigest).png")
        XCTAssertEqual(try Data(contentsOf: cachedIconFile), iconPNG)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: cachedIconFile.path)[.posixPermissions] as? Int, 0o600)

        // 3. Offline restart reloads persisted v2 index and verified local icon with zero network calls!
        Origin.set { _ in throw URLError(.notConnectedToInternet) }
        let offlineCatalog = DesktopAppCatalog(paths: paths)
        await offlineCatalog.startupSweep?.value
        offlineCatalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now }
        )
        offlineCatalog.reload()
        XCTAssertEqual(offlineCatalog.index?.version, 2)
        XCTAssertEqual(offlineCatalog.index?.apps.first?.icon, iconRef)
        let image = await PluginIcon.shared.image(for: .init(
            paths: paths,
            indexIcon: .init(category: .app, ref: offlineCatalog.index?.apps.first?.icon),
            size: .list
        ))
        XCTAssertEqual(image?.width, 48)
    }

    /// XR-1: After accepting v2 at serial S, if a subsequent v2 fetch fails with a transport error
    /// and fallback to same-serial v1 fails with `.rollback`, surface the original v2 network error
    /// (even after v2 has expired), while preserving `.rollback` for genuinely lower-serial v1.
    func testRefreshV2TransportFailureWithSameSerialV1FallbackSurfacesNetworkErrorNotRollback() async throws {
        let paths = try makeRoot()
        let iconPNG = try makePNG(width: 48, height: 48)
        let iconDigest = DesktopAppRules.digest(iconPNG)
        let iconRef = IndexIconRef(url: "https://cchouse.app/apps/icons/\(iconDigest).png",
                                   sha256: iconDigest, size: Int64(iconPNG.count))
        let v2s4 = try signedIndex(serial: 4, diskIDs: [Self.diskA], expiresAt: "2026-12-11T00:00:00Z", version: 2, icon: iconRef)
        let v1s4 = try signedIndex(serial: 4, diskIDs: [Self.diskA], expiresAt: "2026-12-15T00:00:00Z", version: 1, icon: nil)
        let v1s3 = try signedIndex(serial: 3, diskIDs: [Self.diskA], expiresAt: "2026-12-15T00:00:00Z", version: 1, icon: nil)

        let clock = OSAllocatedUnfairLock(initialState: Self.now)
        let store = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { clock.withLock { $0 } },
            downloadRetryDelays: [.zero]
        )
        _ = try store.accept(v2s4)

        // 1. Fresh v2 accepted; v2 fetch times out and fallback fetches same-serial v1 -> must throw URLError(.timedOut), not .rollback.
        Origin.set { request in
            if request.url == DesktopAppIndex.officialV2URL { throw URLError(.timedOut) }
            if request.url == DesktopAppIndex.officialURL { return (200, [:], v1s4) }
            return (404, [:], Data())
        }
        do {
            _ = try await store.fetchPreferredIndex(deadline: ContinuousClock.now.advanced(by: .seconds(5)))
            XCTFail("Expected v2 transport error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut, "Expected original v2 URLError, got \(error)")
        }

        // 2. Even after cached v2 has expired, same-serial v1 fallback must still surface v2 error rather than .rollback.
        clock.withLock { $0 = DesktopAppRules.date("2026-12-12T00:00:00Z")! }
        do {
            _ = try await store.fetchPreferredIndex(deadline: ContinuousClock.now.advanced(by: .seconds(5)))
            XCTFail("Expected v2 transport error after expiry")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut, "Expected original v2 URLError after expiry, got \(error)")
        }

        // 3. Genuine rollback (strictly lower-serial v1) must still be reported as `.rollback`.
        Origin.set { request in
            if request.url == DesktopAppIndex.officialV2URL { throw URLError(.timedOut) }
            if request.url == DesktopAppIndex.officialURL { return (200, [:], v1s3) }
            return (404, [:], Data())
        }
        do {
            _ = try await store.fetchPreferredIndex(deadline: ContinuousClock.now.advanced(by: .seconds(5)))
            XCTFail("Expected rollback for lower-serial v1")
        } catch {
            XCTAssertEqual(error as? DesktopAppError, .rollback)
        }
    }

    private func makePNG(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        return data as Data
    }

    private func makeRoot() throws -> CCHPaths {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-cat-\(UUID().uuidString.prefix(12))")
        try DataLayout.prepare(root)
        roots.append(root)
        return CCHPaths(root: root)
    }

    private func manifestData(baseDiskID: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "version": 1,
            "app_id": DesktopGuest.appID,
            "app_version": "1:2.0~rc1-1",
            "base_disk_id": baseDiskID,
            "architecture": "arm64",
            "packages": [[
                "name": DesktopGuest.appID,
                "version": "1:2.0~rc1-1",
                "architecture": "arm64",
                "size": Self.artifact.count,
                "sha256": Self.pkgDigest
            ]],
            "base_packages": [],
            "ext4_peak_bytes": 1_073_741_824,
            "ext4_peak_inodes": 4096,
            "apfs_growth_bytes": 1_200_000_000,
            "keyring_sha256": String(repeating: "f", count: 64)
        ], options: .sortedKeys)
    }

    private func signedIndex(serial: Int, diskIDs: [String], expiresAt: String = "2026-12-11T00:00:00Z",
                             version: Int = 1, icon: IndexIconRef? = nil) throws -> Data {
        let variants: [[String: Any]] = try diskIDs.map { diskID in
            let m = try manifestData(baseDiskID: diskID)
            return [
                "base_disk_id": diskID,
                "architecture": "arm64",
                "manifest_sha256": DesktopAppRules.digest(m),
                "manifest_size": m.count,
                "artifacts": [[
                    "sha256": Self.pkgDigest,
                    "size": Self.artifact.count,
                    "url": Self.pkgURL
                ]]
            ]
        }
        var app: [String: Any] = [
            "id": DesktopGuest.appID,
            "name": "Desktop",
            "version": "1:2.0~rc1-1",
            "min_app_version": "0.1.21",
            "variants": variants
        ]
        if let icon {
            app["icon"] = [
                "url": icon.url,
                "sha256": icon.sha256,
                "size": icon.size
            ]
        }
        let payload = try JSONSerialization.data(withJSONObject: [
            "format": "cchouse-desktop-app-index",
            "version": version,
            "serial": serial,
            "issued_at": "2026-12-10T00:00:00Z",
            "expires_at": expiresAt,
            "apps": [app],
            "revoked": []
        ], options: .sortedKeys)
        let signature = try signer.signature(for: Data("cchouse-desktop-app-index-v\(version)\0".utf8) + payload)
        return try JSONSerialization.data(withJSONObject: [
            "payload": DesktopAppRules.base64URL(payload),
            "signatures": [[
                "key_id": DesktopAppRules.keyID(signer.publicKey),
                "sig": DesktopAppRules.base64URL(signature)
            ]]
        ])
    }

    private final class Origin: URLProtocol, @unchecked Sendable {
        typealias Handler = (URLRequest) throws -> (Int, [String: String], Data)
        private static let lock = NSLock()
        private static var handle: Handler?
        static func set(_ handler: Handler?) { lock.withLock { handle = handler } }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            let req = request
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let handler = try XCTUnwrap(Self.lock.withLock { Self.handle })
                    let (status, supplied, bytes) = try handler(req)
                    var headers = supplied
                    headers["Content-Length"] = String(bytes.count)
                    let response = try XCTUnwrap(HTTPURLResponse(
                        url: try XCTUnwrap(req.url),
                        statusCode: status,
                        httpVersion: "HTTP/1.1",
                        headerFields: headers
                    ))
                    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocol(self, didLoad: bytes)
                    self.client?.urlProtocolDidFinishLoading(self)
                } catch {
                    self.client?.urlProtocol(self, didFailWithError: error)
                }
            }
        }
    }
}

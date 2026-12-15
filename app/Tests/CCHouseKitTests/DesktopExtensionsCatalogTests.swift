import AppKit
import CCHCore
import CryptoKit
import Darwin
import Foundation
import os
import XCTest
@testable import CCHouseKit

@MainActor
final class DesktopExtensionsCatalogTests: XCTestCase {
    nonisolated private static let now = DesktopAppRules.date("2026-12-10T12:00:00Z")!
    private static let diskA = String(repeating: "a", count: 64)
    private static let diskB = String(repeating: "b", count: 64)
    private static let artifact = Data("extensions deb\n".utf8)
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

    func testApplyIgnoresUnusedBaseDiskIDWhenZeroAccountsExist() throws {
        let (model, _, _) = try makeModel(baseDiskID: Self.diskA, accounts: [])
        defer { model.shutdownControl() }
        XCTAssertTrue(model.runtimes.isEmpty)
        XCTAssertEqual(model.baseInfo?.diskID, Self.diskA)

        let index = try DesktopAppIndex.verify(signedIndex(serial: 1, diskIDs: [Self.diskA]),
                                               keys: [signer.publicKey], now: Self.now)
        let applications = model.extensionsCatalog.applications
        applications.apply(index: index, hostVersion: "0.1.33")
        guard case .loaded(let items) = applications.listing else {
            return XCTFail("Expected loaded listing")
        }
        XCTAssertEqual(items.first?.block, .unsupported(DesktopAppUX.createAccountFirst),
                       "0 accounts with compatible base disk must guide user to create an account rather than caching unused baseInfo.diskID")
        applications.install()
        XCTAssertNil(applications.progress, "install() must remain a no-op when zero accounts exist")
    }

    func testApplyPrefersRealAccountDiskIDOverUnusedBaseDiskIDAndCachesAccountVariant() async throws {
        let (model, paths, _) = try makeModel(baseDiskID: Self.diskA, accounts: [("acct1", Self.diskB)])
        defer { model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value

        let mA = try manifestData(baseDiskID: Self.diskA)
        let mB = try manifestData(baseDiskID: Self.diskB)
        let dA = DesktopAppRules.digest(mA)
        let dB = DesktopAppRules.digest(mB)
        let env = try signedIndex(serial: 1, diskIDs: [Self.diskA, Self.diskB])

        model.store.desktopCatalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now },
            downloadRetryDelays: [.zero]
        )
        let accepted = try model.store.desktopCatalog.artifacts.accept(env)
        model.store.desktopCatalog.reload()

        Origin.set { request in
            if request.url?.lastPathComponent == dA + ".json" { return (200, [:], mA) }
            if request.url?.lastPathComponent == dB + ".json" { return (200, [:], mB) }
            if request.url?.lastPathComponent == "index.json" { return (200, [:], env) }
            return (200, [:], Self.artifact)
        }

        let applications = model.extensionsCatalog.applications
        await model.store.desktopCatalog.backgroundRefreshTask?.value
        XCTAssertEqual(applications.accountDiskIDs, [Self.diskB])
        applications.apply(index: accepted, hostVersion: "0.1.33")
        guard case .loaded(let items) = applications.listing else {
            return XCTFail("Expected loaded listing")
        }
        XCTAssertNil(items.first?.block)

        applications.install()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while applications.progress != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(applications.notice)
        XCTAssertEqual(model.store.desktopCatalog.library?.entries.first?.bundles.map(\.baseDiskID), [Self.diskB],
                       "Install must cache the real account's diskB variant, never unused baseInfo diskA")
        XCTAssertEqual(model.store.desktopCatalog.library?.entries.first?.bundles.map(\.digest), [dB])
    }

    func testInitTriggersNonBlockingStartupBackgroundRefreshWhenEnabled() async throws {
        let (model, paths, _) = try makeModel(baseDiskID: Self.diskA, accounts: [("acct1", Self.diskB)])
        defer { model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value

        let env = try signedIndex(serial: 5, diskIDs: [Self.diskB])
        let calls = OSAllocatedUnfairLock(initialState: 0)
        Origin.set { _ in
            calls.withLock { $0 += 1 }
            return (200, [:], env)
        }
        model.store.desktopCatalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now },
            downloadRetryDelays: [.zero]
        )
        XCTAssertNil(model.store.desktopCatalog.index)

        // Accessing extensionsCatalog.applications triggers non-blocking startup background refresh.
        let applications = model.extensionsCatalog.applications
        XCTAssertEqual(applications.accountDiskIDs, [Self.diskB])
        let task = try XCTUnwrap(model.store.desktopCatalog.backgroundRefreshTask)
        await task.value
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertEqual(model.store.desktopCatalog.index?.serial, 5)
    }

    func testInstallForExplicitTargetDiskIDCachesRequestedVariant() async throws {
        let (model, paths, _) = try makeModel(baseDiskID: Self.diskA, accounts: [("acct1", Self.diskA)])
        defer { model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value

        let mB = try manifestData(baseDiskID: Self.diskB)
        let dB = DesktopAppRules.digest(mB)
        let env = try signedIndex(serial: 1, diskIDs: [Self.diskA, Self.diskB])

        model.store.desktopCatalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now },
            downloadRetryDelays: [.zero]
        )
        _ = try model.store.desktopCatalog.artifacts.accept(env)
        model.store.desktopCatalog.reload()

        Origin.set { request in
            if request.url?.lastPathComponent == dB + ".json" { return (200, [:], mB) }
            if request.url?.lastPathComponent == "index.json" { return (200, [:], env) }
            return (200, [:], Self.artifact)
        }

        let applications = model.extensionsCatalog.applications
        await model.store.desktopCatalog.backgroundRefreshTask?.value
        applications.install(forDiskID: Self.diskB, hostVersion: "0.1.33")
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while applications.progress != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(applications.notice)
        XCTAssertEqual(model.store.desktopCatalog.library?.entries.first?.bundles.map(\.baseDiskID), [Self.diskB])
    }

    func testObservedDiskIDChangeTriggersBackgroundRefreshAndOrphanReclamation() async throws {
        let (model, paths, accountStore) = try makeModel(baseDiskID: Self.diskA, accounts: [("acct1", Self.diskA)])
        defer { model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value

        let mA = try manifestData(baseDiskID: Self.diskA)
        let dA = DesktopAppRules.digest(mA)
        let env1 = try signedIndex(serial: 1, diskIDs: [Self.diskA])
        let env2 = try signedIndex(serial: 2, diskIDs: [Self.diskA, Self.diskB])
        let currentIndex = OSAllocatedUnfairLock(initialState: env1)
        let indexCalls = OSAllocatedUnfairLock(initialState: 0)

        model.store.desktopCatalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now },
            downloadRetryDelays: [.zero]
        )
        Origin.set { request in
            if request.url?.lastPathComponent == "index.json" {
                indexCalls.withLock { $0 += 1 }
                return (200, [:], currentIndex.withLock { $0 })
            }
            if request.url?.lastPathComponent == dA + ".json" { return (200, [:], mA) }
            return (200, [:], Self.artifact)
        }

        let applications = model.extensionsCatalog.applications
        await model.store.desktopCatalog.backgroundRefreshTask?.value
        XCTAssertEqual(indexCalls.withLock { $0 }, 1)
        XCTAssertEqual(model.store.desktopCatalog.index?.serial, 1)

        let selA = try model.store.desktopCatalog.artifacts.selection(
            index: try XCTUnwrap(model.store.desktopCatalog.index),
            baseDiskID: Self.diskA,
            hostVersion: "0.1.33"
        )
        try await model.store.desktopCatalog.cache(selA)
        XCTAssertEqual(model.store.desktopCatalog.library?.entries.first?.bundles.map(\.digest), [dA])

        // Adding an account with diskB fires model.$runtimes -> triggers automatic background index refresh!
        currentIndex.withLock { $0 = env2 }
        let acct2ID = try XCTUnwrap(AccountID("acct2"))
        let acct2Config = try accountStore.save(AccountConfig(
            id: acct2ID, displayName: "acct2", macAddress: "02:11:22:33:44:66",
            cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
            machineIdB64: "BBBB", baseDiskID: Self.diskB
        ))
        let acct2Disk = paths.disk(acct2ID)
        try Data(count: 4096).write(to: acct2Disk)
        try DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: acct2Disk), neverAdmitted: false)
            .write(in: paths.accountDir(acct2ID), root: paths.root)
        _ = model.added(acct2Config)
        await model.store.desktopCatalog.backgroundRefreshTask?.value

        XCTAssertEqual(indexCalls.withLock { $0 }, 2, "Observed disk ID change must trigger background index refresh")
        XCTAssertEqual(model.store.desktopCatalog.index?.serial, 2)
        XCTAssertTrue(model.store.desktopCatalog.supportsDiskID(Self.diskB))

        // Deleting acct1 removes diskA from model.$runtimes -> triggers automatic orphan bundle reclamation!
        let rt1 = try XCTUnwrap(model.runtime(try XCTUnwrap(AccountID("acct1"))))
        model.delete(rt1)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while model.runtime(rt1.id) != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(model.runtime(rt1.id))
        _ = await model.store.desktopCatalog.orphanReclamationTask?.value
        // Ensure reclamation settles even if already completed before awaiting the task reference.
        let settleDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while model.store.desktopCatalog.library?.entries.isEmpty == false, ContinuousClock.now < settleDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.store.desktopCatalog.library?.entries.isEmpty == true,
                      "Bundle for dropped diskA must be reclaimed once no account references diskA")
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.appSHA256Dir.appendingPathComponent(dA).path))
        _ = applications
    }

    private func makeModel(baseDiskID: String, accounts: [(String, String)]) throws -> (AppModel, CCHPaths, AccountStore) {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp/cch-ext-\(UUID().uuidString.prefix(8))")
        roots.append(root)
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let media = Data("base fixture".utf8)
        let sha256 = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        try media.write(to: paths.baseDisk)
        try media.write(to: paths.baseEFI)
        try BaseManifest(
            version: "13.20261204.1",
            diskID: baseDiskID,
            diskSHA256: sha256,
            diskSize: UInt64(media.count),
            efiSHA256: sha256
        ).encoded().write(to: paths.baseManifest)
        for (rawID, diskID) in accounts {
            let id = try XCTUnwrap(AccountID(rawID))
            try store.save(AccountConfig(
                id: id, displayName: rawID, macAddress: "02:11:22:33:44:55",
                cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                machineIdB64: "AAAA", baseDiskID: diskID
            ))
            let diskURL = paths.disk(id)
            try Data(count: 4096).write(to: diskURL)
            try DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: diskURL), neverAdmitted: false)
                .write(in: paths.accountDir(id), root: paths.root)
        }
        let model = try AppModel(paths: paths, secrets: store.secrets)
        return (model, paths, store)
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
            "keyring_sha256": String(repeating: "c", count: 64)
        ], options: .sortedKeys)
    }

    private func signedIndex(serial: Int, diskIDs: [String], minAppVersion: String = "0.1.21") throws -> Data {
        let variants: [[String: Any]] = try diskIDs.map { diskID in
            let manifest = try manifestData(baseDiskID: diskID)
            return [
                "base_disk_id": diskID,
                "architecture": "arm64",
                "manifest_sha256": DesktopAppRules.digest(manifest),
                "manifest_size": manifest.count,
                "artifacts": [[
                    "sha256": Self.pkgDigest,
                    "size": Self.artifact.count,
                    "url": Self.pkgURL
                ]]
            ]
        }
        let app: [String: Any] = [
            "id": DesktopGuest.appID,
            "name": "Desktop",
            "version": "1:2.0~rc1-1",
            "min_app_version": minAppVersion,
            "variants": variants
        ]
        let payload = try JSONSerialization.data(withJSONObject: [
            "format": "cchouse-desktop-app-index",
            "version": 1,
            "serial": serial,
            "issued_at": "2026-12-10T00:00:00Z",
            "expires_at": "2026-12-11T00:00:00Z",
            "apps": [app],
            "revoked": []
        ], options: .sortedKeys)
        let signature = try signer.signature(for: Data("cchouse-desktop-app-index-v1\0".utf8) + payload)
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

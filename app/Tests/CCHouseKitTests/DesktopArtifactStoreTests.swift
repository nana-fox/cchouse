import AppKit
import CCHCore
import CryptoKit
import Darwin
import Foundation
import os
import XCTest
@testable import CCHouseKit

final class DesktopArtifactStoreTests: XCTestCase {
    private static let now = DesktopAppRules.date("2026-12-10T12:00:00Z")!
    private static let base = String(repeating: "a", count: 64)
    private static let manifestDigest = "fd2ee2569423d316e913871ad7b1d56e0a6914813d9196d0209332ef43c99c81"
    private static let pkg = "97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760"
    private static let manifest = Data(#"{"version":1,"app_id":"claude-desktop","app_version":"1:2.0~rc1-1","base_disk_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","architecture":"arm64","packages":[{"name":"claude-desktop","version":"1:2.0~rc1-1","architecture":"arm64","size":9,"sha256":"97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760"}],"base_packages":[],"ext4_peak_bytes":1073741824,"ext4_peak_inodes":4096,"apfs_growth_bytes":1200000000,"keyring_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}"#.utf8)
    private static let artifact = Data("test deb\n".utf8)
    private static let url = "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/example.deb"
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

    func testHighWaterAndRevocationsSurviveExpiryAndFailedReads() throws {
        let store = try makeStore()
        let first = try signed(serial: 1, revoked: ["1:1.00-0"])
        let second = try signed(serial: 2, revoked: ["01:1.0", "1:1.1"])
        _ = try store.accept(first)
        _ = try store.accept(second)
        _ = try store.accept(second)
        XCTAssertThrowsError(try store.accept(first)) { XCTAssertEqual($0 as? DesktopAppError, .rollback) }
        XCTAssertThrowsError(try store.accept(signed(serial: 2, revoked: ["1:1.0", "1:1.1"]))) {
            XCTAssertEqual($0 as? DesktopAppError, .rollback)
        }
        XCTAssertThrowsError(try store.accept(signed(serial: 3, revoked: ["1:1.1"]))) {
            XCTAssertEqual($0 as? DesktopAppError, .rollback)
        }
        XCTAssertThrowsError(try store.accept(signed(serial: 3, revoked: ["01:1.0", "1:1.00"])))
        var expired = store
        expired.now = { Self.now.addingTimeInterval(86_400) }
        XCTAssertThrowsError(try expired.acceptedIndex())
        XCTAssertEqual(try expired.readRevocations().map(\.version), ["01:1.0", "1:1.1"])
        let state = store.paths.appIndexStateFile
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: state.path)[.posixPermissions] as? Int, 0o600)
        try FileManager.default.removeItem(at: state)
        XCTAssertThrowsError(try store.accept(first))
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
        let malformed = Data(#"{"version":0}"#.utf8)
        try FileOps.writeAtomically(malformed, to: state, mode: 0o600)
        XCTAssertThrowsError(try store.accept(second))
        XCTAssertEqual(try Data(contentsOf: state), malformed)
    }

    func testResumeImmutablePublishAndIndependentAccountAdmission() async throws {
        let store = try makeStore()
        let accepted = try store.accept(signed(serial: 1, apps: true))
        let selected = try store.selection(index: accepted, baseDiskID: Self.base, hostVersion: "0.1.21")
        XCTAssertThrowsError(try DesktopAppManifest.verify(Self.manifest + Data([10]), app: selected.app, variant: selected.variant))
        let part = store.paths.appPartDir.appendingPathComponent(Self.manifestDigest, isDirectory: true)
        try FileManager.default.createDirectory(at: part, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileOps.writeAtomically(Self.artifact.prefix(5), to: part.appendingPathComponent(Self.pkg + ".deb"), mode: 0o600)
        Origin.set { request in
            if request.url?.lastPathComponent == Self.manifestDigest + ".json" { return (200, [:], Self.manifest) }
            XCTAssertEqual(request.url?.absoluteString, Self.url)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=5-")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            return (206, ["Content-Range": "bytes 5-8/9"], Data(Self.artifact.dropFirst(5)))
        }
        let progress = ProgressSamples()
        try await store.cache(selected) { progress.add($0) }
        XCTAssertEqual(progress.values.first, .init(receivedBytes: 0, totalBytes: selected.downloadBytes))
        XCTAssertEqual(progress.values.last, .init(receivedBytes: selected.downloadBytes, totalBytes: selected.downloadBytes))
        let published = store.paths.appSHA256Dir.appendingPathComponent(Self.manifestDigest)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: published.path)[.posixPermissions] as? Int, 0o555)
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path))
        let pack = published.appendingPathComponent(Self.pkg + ".deb")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: pack.path)[.posixPermissions] as? Int, 0o444)
        XCTAssertEqual(try Data(contentsOf: pack), Self.artifact)
        let disk = store.paths.root.appendingPathComponent("fixture.raw")
        try Data(count: 4096).write(to: disk)
        let lease = try store.admit(selected, previousDigest: nil, disk: disk) { lease, budget in
            XCTAssertEqual(budget.guestBytes, DesktopSpaceBudget.minimumBytes)
            XCTAssertEqual(budget.guestInodes, DesktopSpaceBudget.minimumInodes)
            XCTAssertEqual(lease.manifest.baseDiskID, Self.base)
            return lease
        }
        _ = try store.accept(signed(serial: 2, revoked: ["01:2.00~rc1-1"]))
        XCTAssertThrowsError(try store.admit(selected, previousDigest: nil, disk: disk) { _, _ in
            XCTFail("Stale selection acquired an account permit")
        })
        _ = try store.beginRemoval()
        XCTAssertThrowsError(try store.finishRemoval())
        withExtendedLifetime(lease) {}
    }

    private func selection(_ store: DesktopArtifactStore) throws -> DesktopArtifactStore.Selection {
        try store.selection(index: store.accept(signed(serial: 1, apps: true)),
                            baseDiskID: Self.base, hostVersion: "0.1.21")
    }

    private func cachedStore() async throws -> (DesktopArtifactStore, DesktopArtifactStore.Selection) {
        let store = try makeStore()
        let selected = try selection(store)
        Origin.set { request in
            (200, [:], request.url?.pathExtension == "json" ? Self.manifest : Self.artifact)
        }
        try await store.cache(selected)
        return (store, selected)
    }

    func testRemovalRetainsReferencedOrUnexpectedBundleContents() async throws {
        let (store, selected) = try await cachedStore()
        let id = try XCTUnwrap(AccountID("fixture"))
        let account = store.paths.accountDir(id)
        try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
        try Data(count: 4096).write(to: store.paths.disk(id))
        var record = DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: store.paths.disk(id)), neverAdmitted: false)
        record.apps = [.init(version: selected.app.version, digest: Self.manifestDigest)]
        try record.write(in: account)
        let directory = store.paths.appSHA256Dir.appendingPathComponent(Self.manifestDigest)
        XCTAssertEqual(chmod(directory.path, 0o700), 0)
        XCTAssertThrowsError(try store.finishRemoval()) { XCTAssertEqual($0 as? DesktopAppError, .busy) }
        XCTAssertEqual(try store.beginRemoval(), [id])
        XCTAssertThrowsError(try store.finishRemoval()) { XCTAssertEqual($0 as? DesktopAppError, .busy) }
        try store.settledRemoval(id)
        XCTAssertThrowsError(try store.finishRemoval()) { XCTAssertEqual($0 as? DesktopAppError, .busy) }
        record.apps = []
        try record.write(in: account)
        XCTAssertEqual(chmod(directory.path, 0o755), 0)
        XCTAssertThrowsError(try store.finishRemoval()) { XCTAssertEqual($0 as? DesktopAppError, .invalidArtifact) }
        XCTAssertEqual(chmod(directory.path, 0o700), 0)
        let unexpected = directory.appendingPathComponent("unexpected")
        try Data([1]).write(to: unexpected)
        XCTAssertThrowsError(try store.finishRemoval()) { XCTAssertEqual($0 as? DesktopAppError, .invalidArtifact) }
        XCTAssertEqual(try Data(contentsOf: unexpected), Data([1]))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("manifest.json")), Self.manifest)
        XCTAssertEqual(try store.library().entries.first?.state, .removing)
    }

    /// SU-6: Pre-desktop legacy accounts without `desktop-apps.json` must not wedge `finishRemoval()`
    /// or `reclaimOrphanBundles()`, while corrupt `desktop-apps.json` must still fail closed.
    func testFinishRemovalAndReclaimOrphanBundlesHandlePreDesktopLegacyAccountWithoutRegistration() async throws {
        let (store, _) = try await cachedStore()
        let legacyID = try XCTUnwrap(AccountID("legacy"))
        let legacyDir = store.paths.accountDir(legacyID)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try Data(count: 4096).write(to: store.paths.disk(legacyID))

        // Orphan bundle directory under apps/sha256/ should be swept even though `legacy` lacks desktop-apps.json.
        let orphanDigest = String(repeating: "f", count: 64)
        let orphanDir = store.paths.appSHA256Dir.appendingPathComponent(orphanDigest, isDirectory: true)
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: false)
        try Data("{}".utf8).write(to: orphanDir.appendingPathComponent("manifest.json"))
        XCTAssertEqual(chmod(orphanDir.path, 0o555), 0)

        // The very same orphan must survive missing configuration or an unreadable registration.
        XCTAssertTrue(try store.reclaimOrphanBundles().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanDir.path))
        let accounts = AccountStore(paths: store.paths, secrets: MemorySecretStore())
        try accounts.save(AccountConfig(id: legacyID, displayName: "Legacy", macAddress: "02:11:22:33:44:55",
                                        cpus: 2, memoryMiB: 4096, network: .offline, proxy: nil,
                                        machineIdB64: "AAAA", baseDiskID: Self.base))
        let registration = store.paths.accountDesktopAppsFile(legacyID)
        try FileOps.writeAtomically(Data("not-json".utf8), to: registration, mode: 0o600)
        XCTAssertTrue(try store.reclaimOrphanBundles().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanDir.path))
        try FileManager.default.removeItem(at: registration)
        XCTAssertEqual(try store.reclaimOrphanBundles(), [orphanDigest])
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanDir.path))

        XCTAssertEqual(try store.beginRemoval(), [legacyID])
        try store.settledRemoval(legacyID)
        try store.finishRemoval()
        XCTAssertTrue(try store.library().entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.paths.appSHA256Dir.appendingPathComponent(Self.manifestDigest).path))

        // Corrupt desktop-apps.json must still fail closed in finishRemoval().
        let (store2, _) = try await cachedStore()
        let corruptID = try XCTUnwrap(AccountID("corrupt"))
        let corruptDir = store2.paths.accountDir(corruptID)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: corruptDir.appendingPathComponent(CCHPaths.accountDesktopAppsName))
        XCTAssertEqual(chmod(corruptDir.appendingPathComponent(CCHPaths.accountDesktopAppsName).path, 0o600), 0)
        XCTAssertEqual(try store2.beginRemoval(), [corruptID])
        try store2.settledRemoval(corruptID)
        XCTAssertThrowsError(try store2.finishRemoval()) { XCTAssertEqual($0 as? DesktopAppError, .busy) }
    }

    @MainActor
    func testResumeRemovalAfterPartialUnlinkHonorsLeaseAndAllowsReinstall() async throws {
        _ = NSApplication.shared
        let (store, selected) = try await cachedStore()
        let directory = store.paths.appSHA256Dir.appendingPathComponent(Self.manifestDigest)
        let manifest = directory.appendingPathComponent("manifest.json")
        XCTAssertEqual(try store.beginRemoval(), [])
        XCTAssertEqual(chmod(directory.path, 0o700), 0)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(Self.pkg + ".deb"))
        XCTAssertTrue(try store.reclaimOrphanBundles().isEmpty)
        let reader = open(directory.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(reader, 0)
        defer { close(reader) }
        XCTAssertEqual(flock(reader, LOCK_SH | LOCK_NB), 0)
        XCTAssertThrowsError(try store.finishRemoval()) { XCTAssertEqual($0 as? DesktopAppError, .busy) }
        XCTAssertEqual(try Data(contentsOf: manifest), Self.manifest)
        XCTAssertEqual(try store.library().entries.first?.pendingAccounts, [])
        XCTAssertEqual(flock(reader, LOCK_UN), 0)

        do {
            try await store.cache(selected)
            XCTFail("Cannot reinstall during removal")
        } catch { XCTAssertEqual(error as? DesktopAppError, .busy) }
        let disk = store.paths.root.appendingPathComponent("fixture.raw")
        try Data(count: 4096).write(to: disk)
        XCTAssertThrowsError(try store.admit(selected, previousDigest: nil, disk: disk) { _, _ in }) {
            XCTAssertEqual($0 as? DesktopAppError, .busy)
        }

        let model = try AppModel(paths: store.paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value
        let applications = model.extensionsCatalog.applications
        let row = try XCTUnwrap(applications.visibleSpec?.rows.first)
        XCTAssertEqual(row.actionTitle, "继续移除")
        XCTAssertTrue(row.actionEnabled)
        XCTAssertFalse(row.detail.contains("退出"))
        applications.remove()
        XCTAssertEqual(applications.visibleSpec?.rows.first?.actionTitle, "正在移除…")
        XCTAssertEqual(applications.visibleSpec?.rows.first?.actionEnabled, false)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while applications.removing, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(applications.removing)
        XCTAssertNil(applications.notice)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertTrue(try store.library().entries.isEmpty)
        try await store.cache(selected)
        XCTAssertEqual(try store.library().entries.first?.state, .cached)
        try store.admit(selected, previousDigest: nil, disk: disk) { lease, _ in
            XCTAssertEqual(lease.manifest.baseDiskID, Self.base)
        }
    }

    func testDesktopRequestIdleTimeout() async throws {
        var https = PluginHTTPS(testProtocol: Origin.self)
        XCTAssertEqual(https.desktopRequestTimeout, 45)
        https.desktopRequestTimeout = 17
        for seconds in [900, 8] {
            let config = https.configuration(desktop: true, timeout: Double(seconds))
            XCTAssertEqual(config.timeoutIntervalForResource, Double(seconds))
            XCTAssertEqual(config.timeoutIntervalForRequest, Double(min(seconds, 17)))
            Origin.set { request in
                XCTAssertEqual(request.timeoutInterval, Double(min(seconds, 17)), accuracy: 0.5)
                return (200, [:], Self.manifest)
            }
            _ = try await https.desktop(url: URL(string: Self.url)!, limit: Self.manifest.count,
                                        deadline: .now.advanced(by: .seconds(seconds)))
        }
    }

    func testSlowPackagesOutliveManifestDeadlineAndDownloadInOrder() async throws {
        var store = try makeStore()
        store.operationTimeout = .milliseconds(400)
        store.https.desktopRequestTimeout = 1
        let dependency = Data("dependency".utf8)
        let digest = DesktopAppRules.digest(dependency)
        let url = "https://deb.debian.org/debian/pool/main/d/dependency.deb"
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.manifest) as? [String: Any])
        var packages = try XCTUnwrap(json["packages"] as? [[String: Any]])
        packages.append(["name": "dependency", "architecture": "arm64", "version": "1",
                         "size": dependency.count, "sha256": digest])
        json["packages"] = packages
        let manifest = try JSONSerialization.data(withJSONObject: json)
        let index = try signed(serial: 1, apps: true, manifest: manifest,
                               dependencies: [["url": url, "size": dependency.count, "sha256": digest]])
        let selected = try store.selection(index: store.accept(index), baseDiskID: Self.base, hostVersion: "0.1.21")
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        Origin.stream { origin in
            let request = origin.request
            if request.url?.pathExtension == "json" { return try origin.respond(manifest) }
            let address = try XCTUnwrap(request.url?.absoluteString)
            calls.withLock { $0.append(address) }
            XCTAssertEqual(request.timeoutInterval, 1, accuracy: 0.01)
            try origin.respond(address == Self.url ? Self.artifact : dependency, interval: 0.08)
        }
        try await store.cache(selected)
        XCTAssertEqual(calls.withLock { $0 }, [Self.url, url])
        XCTAssertEqual(try store.library().entries.first?.state, .cached)
    }

    func testInterruptedDownloadsResetRetriesOnlyPastPreviousHighWaterMark() async throws {
        for stalled in [false, true] {
            let store = try makeStore()
            let ranges = OSAllocatedUnfairLock(initialState: [String]())
            Origin.stream { origin in
                if origin.request.url?.pathExtension == "json" { return try origin.respond(Self.manifest) }
                let attempt = ranges.withLock { calls in
                    calls.append(origin.request.value(forHTTPHeaderField: "Range") ?? "-")
                    return calls.count
                }
                if attempt == 1 { throw URLError(.timedOut) }
                if attempt == 2 || (stalled && attempt <= 4) {
                    // A server ignoring Range and replaying the same prefix must not earn retries.
                    try origin.respond(Self.artifact.prefix(3), length: 9)
                    throw URLError(.networkConnectionLost)
                }
                if attempt == 3 {
                    try origin.respond(Self.artifact.subdata(in: 3..<6), offset: 3, length: 9)
                    throw URLError(.networkConnectionLost)
                }
                try origin.respond(Self.artifact.suffix(3), offset: 6, length: 9)
            }
            let selected = try selection(store)
            if stalled {
                do {
                    try await store.cache(selected)
                    XCTFail("Repeated bytes cannot renew retries")
                } catch {
                    XCTAssertEqual(DesktopAppUX.actionError(error), "下载超时，请重试")
                }
                XCTAssertEqual(ranges.withLock { $0 }, ["-", "-", "bytes=3-", "bytes=3-"])
                let part = store.paths.appPartDir.appendingPathComponent(Self.manifestDigest + "/" + Self.pkg + ".deb")
                XCTAssertEqual(try Data(contentsOf: part), Self.artifact.prefix(3))
                XCTAssertTrue(try store.library().entries.isEmpty)
            } else {
                try await store.cache(selected)
                XCTAssertEqual(ranges.withLock { $0 }, ["-", "-", "bytes=3-", "bytes=6-"])
            }
        }
    }

    func testCorruptionAfterResumeIsClearedAndNeverRegistered() async throws {
        var store = try makeStore()
        store.downloadRetryDelays = [.zero]
        Origin.stream { origin in
            if origin.request.url?.pathExtension == "json" { return try origin.respond(Self.manifest) }
            if origin.request.value(forHTTPHeaderField: "Range") == nil {
                try origin.respond(Self.artifact.prefix(5), length: 9)
                throw URLError(.networkConnectionLost)
            }
            XCTAssertEqual(origin.request.value(forHTTPHeaderField: "Range"), "bytes=5-")
            try origin.respond(Data(count: 4), offset: 5, length: 9)
        }
        do {
            try await store.cache(selection(store))
            XCTFail("Corrupt package registered")
        } catch { XCTAssertEqual(error as? DesktopAppError, .invalidArtifact) }
        let part = store.paths.appPartDir.appendingPathComponent(Self.manifestDigest + "/" + Self.pkg + ".deb")
        XCTAssertTrue(try Data(contentsOf: part).isEmpty)
        XCTAssertTrue(try store.library().entries.isEmpty)
    }

    func testRetryManifestAndArtifactIndependently() async throws {
        let store = try makeStore()
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        Origin.set { request in
            let ext = try XCTUnwrap(request.url?.pathExtension)
            let first = calls.withLock { calls in
                defer { calls.append(ext) }
                return !calls.contains(ext)
            }
            if first { throw URLError(.networkConnectionLost) }
            return (200, [:], ext == "json" ? Self.manifest : Self.artifact)
        }
        try await store.cache(selection(store))
        XCTAssertEqual(calls.withLock { $0 }, ["json", "json", "deb", "deb"])
    }

    func testRetryInvalidResponseAndBadChecksumFromZero() async throws {
        let store = try makeStore()
        let selected = try selection(store)
        let staged = store.paths.appPartDir.appendingPathComponent(Self.manifestDigest)
            .appendingPathComponent(Self.pkg + ".deb")
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        Origin.set { request in
            if request.url?.pathExtension == "json" { return (200, [:], Self.manifest) }
            XCTAssertNil(request.value(forHTTPHeaderField: "Range"))
            XCTAssertEqual(try Data(contentsOf: staged).count, 0)
            switch attempts.withLock({ $0 += 1; return $0 }) {
            case 1: return (503, [:], Data())
            case 2: return (200, [:], Data(count: Self.artifact.count))
            default: return (200, [:], Self.artifact)
            }
        }
        let progress = ProgressSamples()
        try await store.cache(selected) { progress.add($0) }
        XCTAssertEqual(attempts.withLock { $0 }, 3)
        XCTAssertEqual(progress.values.last?.receivedBytes, selected.downloadBytes)
        let published = store.paths.appSHA256Dir.appendingPathComponent(Self.manifestDigest)
        XCTAssertEqual(try Data(contentsOf: published.appendingPathComponent(Self.pkg + ".deb")), Self.artifact)
    }

    func testRetryPreservesPartialBytesUntilRangeIsRejected() async throws {
        let store = try makeStore()
        let selected = try selection(store)
        let part = store.paths.appPartDir.appendingPathComponent(Self.manifestDigest)
        try FileManager.default.createDirectory(at: part, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staged = part.appendingPathComponent(Self.pkg + ".deb")
        try FileOps.writeAtomically(Self.artifact.prefix(5), to: staged, mode: 0o600)
        let ranges = OSAllocatedUnfairLock(initialState: [String]())
        Origin.set { request in
            if request.url?.pathExtension == "json" { return (200, [:], Self.manifest) }
            let range = request.value(forHTTPHeaderField: "Range")
            let attempt = ranges.withLock { ranges in
                ranges.append(range ?? "-")
                return ranges.count
            }
            if attempt == 1 { throw URLError(.networkConnectionLost) }
            if attempt == 2 {
                return (206, ["Content-Range": "bytes 4-8/9"], Data(Self.artifact.dropFirst(5)))
            }
            XCTAssertEqual(try Data(contentsOf: staged).count, 0)
            return (200, [:], Self.artifact)
        }
        try await store.cache(selected)
        XCTAssertEqual(ranges.withLock { $0 }, ["bytes=5-", "bytes=5-", "-"])
    }

    func testExhaustionPreservesErrorsAndOnlyLogsSafeFields() async throws {
        for kind in ["network", "status", "size", "checksum"] {
            var store = try makeStore()
            let logs = OSAllocatedUnfairLock(initialState: [String]())
            store.logDownloadFailure = { line in logs.withLock { $0.append(line) } }
            let corrupt = Data(count: Self.artifact.count)
            Origin.set { request in
                if request.url?.pathExtension == "json" { return (200, [:], Self.manifest) }
                switch kind {
                case "network": throw URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "ignored-detail"])
                case "status": return (503, ["X-Detail": "ignored-detail"], Data())
                case "size": return (200, [:], Self.artifact.dropLast())
                default: return (200, [:], corrupt)
                }
            }
            do {
                try await store.cache(selection(store))
                XCTFail("Unexpected publication")
            } catch {
                switch kind {
                case "network": XCTAssertEqual(DesktopAppUX.actionError(error), "下载超时，请重试")
                case "status", "size": XCTAssertEqual(error as? PluginStoreError, .invalidDownload)
                default: XCTAssertEqual(error as? DesktopAppError, .invalidArtifact)
                }
            }
            let lines = logs.withLock { $0 }
            XCTAssertEqual(lines.count, 3)
            for (index, line) in lines.enumerated() {
                XCTAssertTrue(line.contains("attempt=\(index + 1)/3"))
                XCTAssertTrue(line.contains("file=example.deb host=downloads.claude.ai"))
                XCTAssertTrue(line.contains("expected=9"))
                XCTAssertFalse(line.contains("ignored-detail"))
                XCTAssertFalse(line.contains(store.paths.root.path))
                XCTAssertFalse(line.contains("https://"))
                switch kind {
                case "network": XCTAssertTrue(line.contains("URLError(-1001)"))
                case "status": XCTAssertTrue(line.contains("status=503"))
                case "size": XCTAssertTrue(line.contains("declaredLength=8 reason=length"))
                default:
                    XCTAssertTrue(line.contains("status=200"))
                    XCTAssertTrue(line.contains("actual=9"))
                    XCTAssertTrue(line.contains(Self.pkg.prefix(12)))
                    XCTAssertTrue(line.contains(DesktopAppRules.digest(corrupt).prefix(12)))
                    XCTAssertFalse(line.contains(Self.pkg))
                }
            }
            XCTAssertTrue(try store.library().entries.isEmpty)
        }
    }

    func testRetryBackoffHonorsCancellationAndDeadline() async throws {
        for cancel in [true, false] {
            var store = try makeStore()
            let selected = try selection(store)
            let failed = expectation(description: "First failure")
            let calls = OSAllocatedUnfairLock(initialState: 0)
            Origin.set { request in
                // Only the manifest still has an overall deadline. Cancel during a package retry.
                if cancel && request.url?.pathExtension == "json" { return (200, [:], Self.manifest) }
                calls.withLock { $0 += 1 }
                throw URLError(.timedOut)
            }
            store.downloadRetryDelays = [.seconds(10)]
            store.operationTimeout = cancel ? .seconds(5) : .milliseconds(500)
            store.logDownloadFailure = { _ in failed.fulfill() }
            let start = ContinuousClock.now
            let task = Task { [store] in try await store.cache(selected) }
            await fulfillment(of: [failed], timeout: 2)
            if cancel { task.cancel() }
            do {
                try await task.value
                XCTFail("Unexpected retry")
            } catch {
                if cancel { XCTAssertTrue(error is CancellationError) }
                else {
                    XCTAssertNil(error as? DesktopAppError, "A download timeout must not trigger a catalog refresh")
                    XCTAssertEqual(DesktopAppUX.actionError(error), "下载超时，请重试")
                }
            }
            XCTAssertLessThan(start.duration(to: .now), .seconds(3))
            XCTAssertEqual(calls.withLock { $0 }, 1)
        }
    }

    func testDesktopDownloadErrorsAreDistinct() {
        XCTAssertEqual(DesktopAppUX.listingError(DesktopAppError.expired), "应用列表已过期")
        XCTAssertEqual(DesktopAppUX.actionError(DesktopAppError.expired), "应用列表已过期")
        for code: URLError.Code in [.timedOut, .networkConnectionLost, .notConnectedToInternet] {
            XCTAssertEqual(DesktopAppUX.actionError(URLError(code)), "下载中断，请检查本机网络")
        }
        XCTAssertEqual(DesktopAppUX.actionError(PluginStoreError.invalidDownload), "下载响应异常，请重试")
        XCTAssertEqual(DesktopAppUX.actionError(DesktopAppError.invalidArtifact), "安装包校验失败，请重试")
    }

    func testHostCapacityFailureCarriesRequiredBytesAndVolume() throws {
        let store = try makeStore()
        let required = UInt64.max
        XCTAssertThrowsError(try DesktopArtifactStore.requireDiskSpace(store.paths.root, bytes: required, target: .cache)) {
            XCTAssertEqual($0 as? DesktopSpaceFailure, .macSpace(requiredBytes: required, target: .cache))
        }
    }

    @MainActor
    func testExtensionsListingRejectsVariantWithoutMatchingLocalDisk() throws {
        let item = try extensionsListing(variantMatchesBase: false, variantMatchesOtherAccount: false)
        let row = try XCTUnwrap(DesktopExtensionsCatalog.spec(listing: .loaded([item]), library: []).rows.first)
        XCTAssertFalse(row.actionEnabled)
        XCTAssertNotEqual(row.action, .updateRequired)
        XCTAssertEqual(row.detail, "暂无兼容版本")
        XCTAssertTrue(row.actionTitle.isEmpty)
    }

    @MainActor
    func testOldHostRequiresUpdateEvenWithMatchingDisk() throws {
        let item = try extensionsListing(variantMatchesBase: true, variantMatchesOtherAccount: false, hostVersion: "0.1.20")
        let row = try XCTUnwrap(DesktopExtensionsCatalog.spec(listing: .loaded([item]), library: []).rows.first)
        XCTAssertEqual(row.detail, "需要更新 cchouse")
        XCTAssertFalse(row.actionEnabled)
        XCTAssertTrue(row.actionTitle.isEmpty)
    }

    func testAlreadyElapsedTransferDeadlineIsNotIndexExpiry() async throws {
        do {
            _ = try await PluginHTTPS().desktop(url: URL(string: Self.url)!, limit: 1, deadline: .now)
            XCTFail("Deadline already elapsed")
        } catch {
            XCTAssertEqual(DesktopAppUX.actionError(error), "下载超时，请重试")
        }
    }

    @MainActor
    func testResumeRemovalWhileListingIsLoading() async throws {
        _ = NSApplication.shared
        let paths = try makeStore().paths
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value
        let bundle = ["app_version": "1.0", "base_disk_id": Self.base, "manifest_sha256": Self.manifestDigest]
        let entry: [String: Any] = ["id": DesktopGuest.appID, "name": DesktopAppUX.name,
                                    "state": "removing", "pending_accounts": [], "bundles": [bundle]]
        let bytes = try JSONSerialization.data(withJSONObject: ["version": 1, "entries": [entry]])
        try FileOps.writeAtomically(bytes, to: paths.appLibraryFile, mode: 0o600)
        model.store.desktopCatalog.reload()
        model.sheet = .extensions
        let catalog = model.extensionsCatalog.applications
        let (results, sender) = AsyncStream<DesktopAppIndex>.makeStream()
        defer { sender.finish() }
        catalog.load {
            for await index in results { return index }
            throw CancellationError()
        }
        XCTAssertEqual(catalog.listing, .loading)
        XCTAssertEqual(catalog.visibleSpec?.rows.first?.action, .resumeRemoval)
        catalog.remove()
        XCTAssertTrue(catalog.removing)
        let deadline = ContinuousClock.now + .seconds(2)
        while catalog.removing && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(catalog.removing)
        XCTAssertNil(catalog.notice)
        XCTAssertEqual(model.store.desktopCatalog.library?.entries.count, 0)
        XCTAssertEqual(catalog.visibleSpec?.status, ExtensionsSheetSpec.loading)
        let index = try DesktopAppIndex.verify(signed(serial: 1, apps: true), keys: [signer.publicKey], now: Self.now)
        sender.yield(index)
        let loaded = ContinuousClock.now + .seconds(2)
        while catalog.listing == .loading && ContinuousClock.now < loaded { try await Task.sleep(for: .milliseconds(5)) }
        let expected = index.apps.first?.supports(hostVersion: ExtensionsCatalog.appVersion) == true ? "安装" : ""
        XCTAssertEqual(catalog.visibleSpec?.rows.first?.actionTitle, expected)
        let empty = try DesktopAppIndex.verify(signed(serial: 2), keys: [signer.publicKey], now: Self.now)
        catalog.apply(index: empty, hostVersion: "0.1.27")
        XCTAssertNil(catalog.visibleSpec)
    }

    @MainActor
    func testExtensionsListingIgnoresUnusedBaseVariantWithoutMatchingAccount() throws {
        XCTAssertEqual(
            try extensionsListing(variantMatchesBase: true, variantMatchesOtherAccount: false).block,
            .unsupported(DesktopAppUX.unsupported)
        )
    }

    @MainActor
    func testExtensionsListingAcceptsVariantMatchingNonSelectedAccount() throws {
        XCTAssertNil(try extensionsListing(variantMatchesBase: false, variantMatchesOtherAccount: true).block)
    }

    @MainActor
    private func extensionsListing(variantMatchesBase: Bool, variantMatchesOtherAccount: Bool,
                                   hostVersion: String = "0.1.24") throws -> ExtensionsSheetSpec.IndexItem {
        let root = URL(fileURLWithPath: "/tmp/cch-catalog-\(UUID().uuidString.prefix(8))")
        roots.append(root)
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let baseID = variantMatchesBase ? Self.base : String(repeating: "b", count: 64)
        let selectedDiskID = String(repeating: "c", count: 64)
        let otherDiskID = variantMatchesOtherAccount ? Self.base : String(repeating: "d", count: 64)
        let media = Data("base fixture".utf8)
        let sha256 = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        try media.write(to: paths.baseDisk)
        try media.write(to: paths.baseEFI)
        try BaseManifest(version: "13.20261204.1", diskID: baseID, diskSHA256: sha256,
                         diskSize: UInt64(media.count), efiSHA256: sha256).encoded().write(to: paths.baseManifest)
        let selected = try XCTUnwrap(AccountID("selected"))
        let other = try XCTUnwrap(AccountID("other"))
        for (id, diskID) in [(selected, selectedDiskID), (other, otherDiskID)] {
            try store.save(AccountConfig(id: id, displayName: id.rawValue, macAddress: "02:11:22:33:44:55",
                                         cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                                         machineIdB64: "AAAA", baseDiskID: diskID))
        }
        let model = try AppModel(paths: paths, secrets: store.secrets)
        defer { model.shutdownControl() }
        model.selectedID = selected
        XCTAssertEqual(model.baseInfo?.diskID, baseID)
        XCTAssertEqual(model.selected?.config.baseDiskID, selectedDiskID)
        XCTAssertEqual(model.runtimes.first { $0.id == other }?.config.baseDiskID, otherDiskID)

        let index = try DesktopAppIndex.verify(signed(serial: 1, apps: true), keys: [signer.publicKey], now: Self.now)
        let catalog = model.extensionsCatalog.applications
        catalog.apply(index: index, hostVersion: hostVersion)
        guard case .loaded(let items) = catalog.listing else {
            XCTFail("Expected a loaded desktop extensions listing")
            throw DesktopAppError.unavailable
        }
        XCTAssertEqual(items.map(\.id), [DesktopGuest.appID])
        return try XCTUnwrap(items.first)
    }

    private final class ProgressSamples: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [DesktopArtifactStore.DownloadProgress] = []
        var values: [DesktopArtifactStore.DownloadProgress] { lock.withLock { samples } }
        func add(_ sample: DesktopArtifactStore.DownloadProgress) { lock.withLock { samples.append(sample) } }
    }

    func testExpiryDuringPackageDownloadRefusesPublication() async throws {
        var store = try makeStore()
        let clock = OSAllocatedUnfairLock(initialState: Self.now)
        store.now = { clock.withLock { $0 } }
        let selected = try selection(store)
        Origin.set { request in
            if request.url?.pathExtension == "json" { return (200, [:], Self.manifest) }
            clock.withLock { $0.addTimeInterval(86_400) }
            return (200, [:], Self.artifact)
        }
        do {
            try await store.cache(selected)
            XCTFail("Expired selection published")
        } catch { XCTAssertEqual(error as? DesktopAppError, .expired) }
        XCTAssertTrue(try store.library().entries.isEmpty)
    }

    func testAdvanceDuringDownloadRefusesPublicationAndLeavesResumableBytes() async throws {
        let store = try makeStore()
        let accepted = try store.accept(signed(serial: 1, apps: true))
        let selected = try store.selection(index: accepted, baseDiskID: Self.base, hostVersion: "0.1.21")
        let updated = try signed(serial: 2, revoked: ["1:2.0~rc1-1"])
        Origin.set { request in
            if request.url?.lastPathComponent == Self.manifestDigest + ".json" {
                XCTAssertEqual(try store.accept(updated).serial, 2)
                return (200, [:], Self.manifest)
            }
            return (200, [:], Self.artifact)
        }
        do {
            try await store.cache(selected)
            XCTFail("Stale artifact published")
        } catch { XCTAssertEqual(error as? DesktopAppError, .authorizationChanged) }
        XCTAssertTrue(try store.library().entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.appSHA256Dir.appendingPathComponent(Self.manifestDigest).path))
        let staged = store.paths.appPartDir.appendingPathComponent(Self.manifestDigest).appendingPathComponent(Self.pkg + ".deb")
        XCTAssertEqual(try Data(contentsOf: staged), Self.artifact)
    }

    func testReplacementDiskCannotReuseRegistrationOrLegacyProof() throws {
        let paths = try makeStore().paths
        let account = AccountID("fixture")!
        let directory = paths.accountDir(account)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let disk = paths.disk(account)
        try Data(count: 4096).write(to: disk)
        XCTAssertNil(try DesktopAppRegistration.read(in: directory))
        try DesktopAppRegistration.recordFreshClone(in: directory)
        let first = try XCTUnwrap(DesktopAppRegistration.read(in: directory))
        XCTAssertTrue(first.neverAdmitted)
        let admitted = try DesktopAppRegistration.admitDevice(in: directory, disk: first.disk)
        XCTAssertFalse(admitted.neverAdmitted)
        XCTAssertTrue(first.matches(admitted))
        try Data(count: 4096).write(to: disk, options: .atomic)
        let changed = try DesktopDiskIdentity(disk: disk)
        XCTAssertNotEqual(changed, admitted.disk)
        XCTAssertThrowsError(try DesktopAppRegistration.admitDevice(in: directory, disk: changed))
        XCTAssertEqual(try DesktopAppRegistration.read(in: directory), admitted)
    }

    func testRegistrationResolvesOnlyTheConfiguredRootAlias() throws {
        let parent = try makeStore().paths.root
        let actual = parent.appendingPathComponent("actual", isDirectory: true)
        let alias = parent.appendingPathComponent("alias", isDirectory: true)
        let paths = CCHPaths(root: alias)
        let id = AccountID("fixture")!
        let directory = actual.appendingPathComponent("accounts/fixture")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: actual)
        try Data(count: 4096).write(to: paths.disk(id))
        try DesktopAppRegistration.recordFreshClone(in: paths.accountDir(id), root: paths.root)
        let record = try DesktopAppRegistration.read(in: paths.accountDir(id), root: paths.root)
        XCTAssertEqual(record, try DesktopAppRegistration.read(in: directory))
        let linked = paths.accountsDir.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: directory)
        XCTAssertThrowsError(try DesktopAppRegistration.read(in: linked, root: paths.root))
    }

    func testCrossBundleReuseHitsVerifiedArtifactWithZeroDebNetworkRequests() async throws {
        var store = try makeStore()
        let secondBase = String(repeating: "e", count: 64)
        let secondManifest = Data(#"{"version":1,"app_id":"claude-desktop","app_version":"1:2.0~rc1-1","base_disk_id":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","architecture":"arm64","packages":[{"name":"claude-desktop","version":"1:2.0~rc1-1","architecture":"arm64","size":9,"sha256":"97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760"}],"base_packages":[],"ext4_peak_bytes":1073741824,"ext4_peak_inodes":4096,"apfs_growth_bytes":1200000000,"keyring_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}"#.utf8)
        let secondDigest = DesktopAppRules.digest(secondManifest)
        let env = try signedTwoVariants(secondBase: secondBase, secondManifest: secondManifest, secondDigest: secondDigest)
        let accepted = try store.accept(env)
        let firstSelection = try store.selection(index: accepted, baseDiskID: Self.base, hostVersion: "0.1.33")
        let secondSelection = try store.selection(index: accepted, baseDiskID: secondBase, hostVersion: "0.1.33")

        let debRequests = OSAllocatedUnfairLock(initialState: 0)
        Origin.set { request in
            if request.url?.lastPathComponent == Self.manifestDigest + ".json" { return (200, [:], Self.manifest) }
            if request.url?.lastPathComponent == secondDigest + ".json" { return (200, [:], secondManifest) }
            debRequests.withLock { $0 += 1 }
            return (200, [:], Self.artifact)
        }
        try await store.cache(firstSelection)
        XCTAssertEqual(debRequests.withLock { $0 }, 1)

        // Same volume: shared .deb is cloned, both apps coexist, headroom is counted once.
        let disk = store.paths.root.appendingPathComponent("fixture.raw")
        try Data(count: 4096).write(to: disk)
        let checkedSpace = OSAllocatedUnfairLock(initialState: [UInt64]())
        store.hostSpaceOverride = { _, bytes in checkedSpace.withLock { $0.append(bytes) } }

        let progress = ProgressSamples()
        try await store.cache(secondSelection, replacing: Self.manifestDigest, on: disk) { progress.add($0) }
        XCTAssertEqual(debRequests.withLock { $0 }, 1, "Shared .deb must be reused across bundles without redownloading")
        let budget = try store.cachedBudget(secondSelection, previousDigest: Self.manifestDigest)
        let required = UInt64(secondManifest.count) + budget.hostGrowth + DesktopSpaceBudget.hostHeadroomBytes
        XCTAssertEqual(checkedSpace.withLock { $0 }, [required])
        XCTAssertEqual(progress.values.first, .init(receivedBytes: 0, totalBytes: secondSelection.downloadBytes))
        XCTAssertEqual(progress.values.last, .init(receivedBytes: secondSelection.downloadBytes, totalBytes: secondSelection.downloadBytes))

        let firstPack = store.paths.appSHA256Dir.appendingPathComponent(Self.manifestDigest).appendingPathComponent(Self.pkg + ".deb")
        let secondPack = store.paths.appSHA256Dir.appendingPathComponent(secondDigest).appendingPathComponent(Self.pkg + ".deb")
        var statA = stat()
        var statB = stat()
        XCTAssertEqual(lstat(firstPack.path, &statA), 0)
        XCTAssertEqual(lstat(secondPack.path, &statB), 0)
        XCTAssertEqual(statA.st_mode & 0o7777, 0o444)
        XCTAssertEqual(statB.st_mode & 0o7777, 0o444)
        XCTAssertEqual(statA.st_nlink, 1, "Original sealed artifact must keep st_nlink == 1")
        XCTAssertEqual(statB.st_nlink, 1, "Cloned sealed artifact must keep st_nlink == 1")
        XCTAssertNotEqual(statA.st_ino, statB.st_ino, "APFS clonefile produces an independent inode")

        try store.admit(firstSelection, previousDigest: nil, disk: disk) { lease, _ in
            XCTAssertEqual(lease.manifest.baseDiskID, Self.base)
        }
        try store.admit(secondSelection, previousDigest: nil, disk: disk) { lease, _ in
            XCTAssertEqual(lease.manifest.baseDiskID, secondBase)
        }
    }

    func testCrossBundleReuseFallsBackToVerifiedCopyWhenClonefileFails() async throws {
        var store = try makeStore()
        let secondBase = String(repeating: "e", count: 64)
        let secondManifest = Data(#"{"version":1,"app_id":"claude-desktop","app_version":"1:2.0~rc1-1","base_disk_id":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","architecture":"arm64","packages":[{"name":"claude-desktop","version":"1:2.0~rc1-1","architecture":"arm64","size":9,"sha256":"97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760"}],"base_packages":[],"ext4_peak_bytes":1073741824,"ext4_peak_inodes":4096,"apfs_growth_bytes":1200000000,"keyring_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}"#.utf8)
        let secondDigest = DesktopAppRules.digest(secondManifest)
        let env = try signedTwoVariants(secondBase: secondBase, secondManifest: secondManifest, secondDigest: secondDigest)
        let accepted = try store.accept(env)
        let firstSelection = try store.selection(index: accepted, baseDiskID: Self.base, hostVersion: "0.1.33")
        let secondSelection = try store.selection(index: accepted, baseDiskID: secondBase, hostVersion: "0.1.33")

        let debRequests = OSAllocatedUnfairLock(initialState: 0)
        Origin.set { request in
            if request.url?.lastPathComponent == Self.manifestDigest + ".json" { return (200, [:], Self.manifest) }
            if request.url?.lastPathComponent == secondDigest + ".json" { return (200, [:], secondManifest) }
            debRequests.withLock { $0 += 1 }
            return (200, [:], Self.artifact)
        }
        try await store.cache(firstSelection)
        XCTAssertEqual(debRequests.withLock { $0 }, 1)

        // Simulate EXDEV / ENOTSUP from fclonefileat: must fall back to verified local copy with 0 .deb requests.
        let cloneAttempts = OSAllocatedUnfairLock(initialState: 0)
        store.cloneArtifact = { _, _, _ in
            cloneAttempts.withLock { $0 += 1 }
            errno = EXDEV
            return -1
        }
        try await store.cache(secondSelection)
        XCTAssertGreaterThanOrEqual(cloneAttempts.withLock { $0 }, 1)
        XCTAssertEqual(debRequests.withLock { $0 }, 1, "Fallback copy must still avoid redownloading shared .deb")

        let secondPack = store.paths.appSHA256Dir.appendingPathComponent(secondDigest).appendingPathComponent(Self.pkg + ".deb")
        XCTAssertEqual(try Data(contentsOf: secondPack), Self.artifact)
        var info = stat()
        XCTAssertEqual(lstat(secondPack.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o7777, 0o444)
        XCTAssertEqual(info.st_nlink, 1)
    }

    func testCrossBundleReuseFallsBackToDownloadWhenExistingArtifactIsCorrupted() async throws {
        let store = try makeStore()
        let secondBase = String(repeating: "e", count: 64)
        let secondManifest = Data(#"{"version":1,"app_id":"claude-desktop","app_version":"1:2.0~rc1-1","base_disk_id":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","architecture":"arm64","packages":[{"name":"claude-desktop","version":"1:2.0~rc1-1","architecture":"arm64","size":9,"sha256":"97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760"}],"base_packages":[],"ext4_peak_bytes":1073741824,"ext4_peak_inodes":4096,"apfs_growth_bytes":1200000000,"keyring_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}"#.utf8)
        let secondDigest = DesktopAppRules.digest(secondManifest)
        let env = try signedTwoVariants(secondBase: secondBase, secondManifest: secondManifest, secondDigest: secondDigest)
        let accepted = try store.accept(env)
        let firstSelection = try store.selection(index: accepted, baseDiskID: Self.base, hostVersion: "0.1.33")
        let secondSelection = try store.selection(index: accepted, baseDiskID: secondBase, hostVersion: "0.1.33")

        let debRequests = OSAllocatedUnfairLock(initialState: 0)
        Origin.set { request in
            if request.url?.lastPathComponent == Self.manifestDigest + ".json" { return (200, [:], Self.manifest) }
            if request.url?.lastPathComponent == secondDigest + ".json" { return (200, [:], secondManifest) }
            debRequests.withLock { $0 += 1 }
            return (200, [:], Self.artifact)
        }
        try await store.cache(firstSelection)
        XCTAssertEqual(debRequests.withLock { $0 }, 1)

        // Corrupt the first bundle's .deb (same byte length, different content) and re-seal.
        let firstDir = store.paths.appSHA256Dir.appendingPathComponent(Self.manifestDigest)
        let firstPack = firstDir.appendingPathComponent(Self.pkg + ".deb")
        XCTAssertEqual(chmod(firstDir.path, 0o700), 0)
        XCTAssertEqual(chmod(firstPack.path, 0o600), 0)
        let corrupted = Data("XXXX deb\n".utf8)
        XCTAssertEqual(corrupted.count, Self.artifact.count)
        try corrupted.write(to: firstPack)
        XCTAssertEqual(chmod(firstPack.path, 0o444), 0)
        XCTAssertEqual(chmod(firstDir.path, 0o555), 0)

        // Caching secondSelection must reject the corrupted artifact and redownload a clean copy.
        try await store.cache(secondSelection)
        XCTAssertEqual(debRequests.withLock { $0 }, 2, "Corrupted cached artifact must be rejected and redownloaded")
        let secondPack = store.paths.appSHA256Dir.appendingPathComponent(secondDigest).appendingPathComponent(Self.pkg + ".deb")
        XCTAssertEqual(try Data(contentsOf: secondPack), Self.artifact)
    }

    func testOrphanBundleReclamationRemovesUnreferencedAndPreservesReferencedAndLeased() async throws {
        let store = try makeStore()
        let secondBase = String(repeating: "e", count: 64)
        let secondManifest = Data(#"{"version":1,"app_id":"claude-desktop","app_version":"1:2.0~rc1-1","base_disk_id":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","architecture":"arm64","packages":[{"name":"claude-desktop","version":"1:2.0~rc1-1","architecture":"arm64","size":9,"sha256":"97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760"}],"base_packages":[],"ext4_peak_bytes":1073741824,"ext4_peak_inodes":4096,"apfs_growth_bytes":1200000000,"keyring_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}"#.utf8)
        let secondDigest = DesktopAppRules.digest(secondManifest)
        let env = try signedTwoVariants(secondBase: secondBase, secondManifest: secondManifest, secondDigest: secondDigest)
        let accepted = try store.accept(env)
        let firstSelection = try store.selection(index: accepted, baseDiskID: Self.base, hostVersion: "0.1.33")
        let secondSelection = try store.selection(index: accepted, baseDiskID: secondBase, hostVersion: "0.1.33")

        Origin.set { request in
            if request.url?.lastPathComponent == Self.manifestDigest + ".json" { return (200, [:], Self.manifest) }
            if request.url?.lastPathComponent == secondDigest + ".json" { return (200, [:], secondManifest) }
            return (200, [:], Self.artifact)
        }
        try await store.cache(firstSelection)
        try await store.cache(secondSelection)
        XCTAssertEqual(Set(try store.library().entries.first?.bundles.map(\.digest) ?? []),
                       [Self.manifestDigest, secondDigest])

        // Create one real account referencing only Self.base.
        let accountStore = AccountStore(paths: store.paths, secrets: MemorySecretStore())
        let acctID = try XCTUnwrap(AccountID("acct1"))
        try accountStore.save(AccountConfig(
            id: acctID, displayName: "Acct 1", macAddress: "02:11:22:33:44:55",
            cpus: 2, memoryMiB: 4096, network: .offline, proxy: nil,
            machineIdB64: "AAAA", baseDiskID: Self.base
        ))
        let acctDir = store.paths.accountDir(acctID)
        let diskURL = store.paths.disk(acctID)
        try Data(count: 4096).write(to: diskURL)
        var reg = DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: diskURL), neverAdmitted: false)
        try reg.write(in: acctDir, root: store.paths.root)

        // A second environment with a different effective base still needs its own bundle.
        let oldID = try XCTUnwrap(AccountID("legacy"))
        var legacy = AccountConfig(id: oldID, displayName: "Legacy", macAddress: "02:11:22:33:44:56",
                                   cpus: 2, memoryMiB: 4096, network: .offline, proxy: nil,
                                   machineIdB64: "AAAA", baseDiskID: Self.base)
        legacy.effectiveBaseDiskID = secondBase
        try accountStore.save(legacy)
        XCTAssertTrue(try store.reclaimOrphanBundles().isEmpty)
        XCTAssertEqual(Set(try store.library().entries.first?.bundles.map(\.digest) ?? []),
                       [Self.manifestDigest, secondDigest])
        try FileManager.default.removeItem(at: store.paths.accountDir(oldID))

        // 1. Reclaim removes unreferenced secondDigest while keeping Self.base's bundle.
        let reclaimed1 = try store.reclaimOrphanBundles()
        XCTAssertEqual(reclaimed1, [secondDigest])
        XCTAssertEqual(try store.library().entries.first?.bundles.map(\.digest), [Self.manifestDigest])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.paths.appSHA256Dir.appendingPathComponent(Self.manifestDigest).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.appSHA256Dir.appendingPathComponent(secondDigest).path))

        // 2. Active BundleLease strictly protects an otherwise unreferenced bundle.
        try await store.cache(secondSelection)
        do {
            let lease = try store.admit(secondSelection, previousDigest: nil, disk: diskURL) { lease, _ in lease }
            XCTAssertTrue(try store.reclaimOrphanBundles().isEmpty, "Leased bundle must not be reclaimed")
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.paths.appSHA256Dir.appendingPathComponent(secondDigest).path))
            withExtendedLifetime(lease) {}
        }
        XCTAssertEqual(try store.reclaimOrphanBundles(), [secondDigest], "Bundle is reclaimed once lease is released")

        // 3. Installed digest in desktop-apps.json strictly protects bundle even if config.baseDiskID differs.
        try await store.cache(secondSelection)
        reg.apps = [.init(version: secondSelection.app.version, digest: secondDigest)]
        try reg.write(in: acctDir, root: store.paths.root)
        XCTAssertTrue(try store.reclaimOrphanBundles().isEmpty, "Installed digest must not be reclaimed")

        // 4. Pending desktop job strictly aborts reclamation.
        reg.apps = []
        reg.pending = .init(jobID: DesktopGuest.newID(), kind: .install)
        try reg.write(in: acctDir, root: store.paths.root)
        XCTAssertTrue(try store.reclaimOrphanBundles().isEmpty, "Pending job must abort orphan reclamation")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.paths.appSHA256Dir.appendingPathComponent(secondDigest).path))
        reg.pending = nil
        try reg.write(in: acctDir, root: store.paths.root)

        // 5. Active transfer lock in part/ strictly protects digest.
        let lockPath = store.paths.appPartDir.appendingPathComponent(secondDigest + ".lock").path
        let lockFD = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        XCTAssertEqual(flock(lockFD, LOCK_EX | LOCK_NB), 0)
        XCTAssertTrue(try store.reclaimOrphanBundles().isEmpty, "Active transfer lock must protect digest")
        close(lockFD)

        // 6. Removing all accounts reclaims all bundles and leaves a valid empty library.
        try FileManager.default.removeItem(at: acctDir)
        let reclaimedAll = try store.reclaimOrphanBundles()
        XCTAssertEqual(reclaimedAll, [Self.manifestDigest, secondDigest])
        XCTAssertTrue(try store.library().entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.appSHA256Dir.appendingPathComponent(Self.manifestDigest).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.appSHA256Dir.appendingPathComponent(secondDigest).path))
    }

    private func signedTwoVariants(secondBase: String, secondManifest: Data, secondDigest: String) throws -> Data {
        let app: [String: Any] = [
            "id": DesktopGuest.appID, "name": "Desktop", "version": "1:2.0~rc1-1", "min_app_version": "0.1.21",
            "variants": [
                ["base_disk_id": Self.base, "architecture": "arm64", "manifest_sha256": Self.manifestDigest,
                 "manifest_size": Self.manifest.count,
                 "artifacts": [["sha256": Self.pkg, "size": Self.artifact.count, "url": Self.url]]],
                ["base_disk_id": secondBase, "architecture": "arm64", "manifest_sha256": secondDigest,
                 "manifest_size": secondManifest.count,
                 "artifacts": [["sha256": Self.pkg, "size": Self.artifact.count, "url": Self.url]]]
            ]
        ]
        let payload = try JSONSerialization.data(withJSONObject: [
            "format": "cchouse-desktop-app-index", "version": 1, "serial": 1,
            "issued_at": "2026-12-10T00:00:00Z", "expires_at": "2026-12-11T00:00:00Z",
            "apps": [app], "revoked": []
        ], options: .sortedKeys)
        let sig = try signer.signature(for: Data("cchouse-desktop-app-index-v1\0".utf8) + payload)
        return try JSONSerialization.data(withJSONObject: [
            "payload": DesktopAppRules.base64URL(payload),
            "signatures": [["key_id": DesktopAppRules.keyID(signer.publicKey), "sig": DesktopAppRules.base64URL(sig)]]
        ])
    }

    private func makeStore() throws -> DesktopArtifactStore {
        let paths = CCHPaths(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-app-\(UUID().uuidString.prefix(12))"))
        try DataLayout.prepare(paths.root)
        roots.append(paths.root)
        return .init(paths: paths, https: PluginHTTPS(testProtocol: Origin.self),
                     keys: [signer.publicKey], now: { Self.now }, downloadRetryDelays: [.zero, .zero])
    }

    private func signed(serial: Int, revoked: [String] = [], apps: Bool = false,
                        manifest: Data = DesktopArtifactStoreTests.manifest,
                        dependencies: [[String: Any]] = []) throws -> Data {
        let app: [String: Any] = [
            "id": DesktopGuest.appID, "name": "Desktop", "version": "1:2.0~rc1-1", "min_app_version": "0.1.21",
            "variants": [["base_disk_id": Self.base, "architecture": "arm64", "manifest_sha256": DesktopAppRules.digest(manifest),
                          "manifest_size": manifest.count,
                          "artifacts": [["sha256": Self.pkg, "size": Self.artifact.count, "url": Self.url]] + dependencies]]
        ]
        let payload = try JSONSerialization.data(withJSONObject: [
            "format": "cchouse-desktop-app-index", "version": 1, "serial": serial,
            "issued_at": "2026-12-10T00:00:00Z", "expires_at": "2026-12-11T00:00:00Z",
            "apps": apps ? [app] : [], "revoked": revoked.map { ["id": DesktopGuest.appID, "version": $0] }
        ], options: .sortedKeys)
        let signature = try signer.signature(for: Data("cchouse-desktop-app-index-v1\0".utf8) + payload)
        return try JSONSerialization.data(withJSONObject: [
            "payload": DesktopAppRules.base64URL(payload),
            "signatures": [["key_id": DesktopAppRules.keyID(signer.publicKey), "sig": DesktopAppRules.base64URL(signature)]]
        ])
    }

    private final class Origin: URLProtocol, @unchecked Sendable {
        typealias Handler = (URLRequest) throws -> (Int, [String: String], Data)
        private static let lock = NSLock()
        private static var handle: ((Origin) throws -> Void)?
        static func stream(_ handler: @escaping (Origin) throws -> Void) { lock.withLock { handle = handler } }
        static func set(_ handler: Handler?) {
            guard let handler else { lock.withLock { handle = nil }; return }
            stream { origin in
                let (status, headers, bytes) = try handler(origin.request)
                try origin.respond(bytes, status: status, headers: headers)
            }
        }
        func respond(_ bytes: Data, status: Int = 200, headers: [String: String] = [:],
                     offset: Int = 0, length: Int? = nil, interval: TimeInterval = 0) throws {
            let total = length ?? bytes.count
            var fields = headers
            fields["Content-Type"] = "application/octet-stream"
            fields["Content-Length"] = String(total - offset)
            if offset > 0 { fields["Content-Range"] = "bytes \(offset)-\(total - 1)/\(total)" }
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: offset > 0 ? 206 : status,
                                                         httpVersion: "HTTP/1.1", headerFields: fields))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if interval == 0 { client?.urlProtocol(self, didLoad: bytes); return }
            for byte in bytes {
                Thread.sleep(forTimeInterval: interval)
                client?.urlProtocol(self, didLoad: Data([byte]))
            }
        }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            do {
                let handler = try XCTUnwrap(Self.lock.withLock { Self.handle })
                try handler(self)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                // Let URLSession deliver any prefix to the data delegate before the connection drops.
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { [self] in
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
        }
    }
}
